defmodule Ineffective.CallbackTest do
  use Ineffective.EffectCase, async: false

  @code """
  defmodule Provider do
    use Ineffective
    @effect :provider
    def call(x \\\\ 1), do: x
  end
  defmodule Repo do
    def transaction(fun), do: fun.()
    def transaction(fun, _options), do: fun.()
    def rescued(fun), do: (try do fun.() rescue _ -> 1 end)
  end
  """

  @rules [{"Repo.transaction/1", callbacks: [deny: [:provider]]}]

  defp violations(code, rules \\ @rules, options \\ [], others \\ "") do
    modules = compile("#{@code}\n#{others}\ndefmodule Shop do\n#{code}\nend")
    options = options(modules, [effects: [provider: []]] ++ options)

    for violation <- Ineffective.check([Shop, Repo], rules, options) do
      assert violation.callback?
      {_, name, _} = violation.function
      {name, violation.effect}
    end
    |> Enum.sort()
  end

  test "are only checked while they run" do
    code = """
    def before do
      Provider.call()
      Repo.transaction(fn -> :ok end)
    end

    def later, do: Repo.transaction(fn -> &Provider.call/0 end).()
    def inside, do: Repo.transaction(fn -> Provider.call() end)
    def captured, do: Repo.transaction(&Provider.call/0)
    def other, do: Repo.transaction(&Provider.call/0, [])
    """

    assert violations(code) == [captured: :provider, inside: :provider]
  end

  test "are reported where they are given, not for callers of that" do
    code = """
    def public, do: helper()
    def twice, do: helper()
    defp helper, do: Repo.transaction(fn -> Provider.call() end)
    def given, do: through(&Provider.call/0)
    defp through(f), do: Repo.transaction(fn -> f.() end)
    def nested, do: Enum.each([1], fn _ -> Repo.transaction(&Provider.call/0) end)
    """

    assert violations(code) == [given: :provider, helper: :provider, nested: :provider]
  end

  test "are checked if exceptions are caught" do
    code = """
    def outside do
      Repo.transaction(fn -> Provider.call() && raise "a" end)
    rescue
      _ -> :error
    end

    def inside do
      Repo.transaction(fn -> (try do Provider.call() rescue _ -> 1 end) end)
    end
    """

    assert violations(code) == [inside: :provider, outside: :provider]
    rules = [{"Repo.rescued/1", callbacks: [deny: [:raise]]}]
    assert violations("def run, do: Repo.rescued(fn -> raise \"a\" end)", rules) == [run: :raise]
  end

  test "are denied if they are not known" do
    code = """
    def missing, do: Repo.transaction(&Missing.run/0)
    def dynamic, do: Repo.transaction(fn -> apply(:ets.first(:a), :ets.first(:a), [1]) end)
    def stored, do: Repo.transaction(Process.get(:callback))
    def parameter(f), do: Repo.transaction(f)
    """

    assert violations(code) == [dynamic: :dynamic, missing: :unavailable]

    rules = [{"Repo.transaction/1", callbacks: [deny: [:provider, :hook], allow: [:dynamic]]}]
    assert violations(code, rules) == [stored: :hook]
  end

  test "are found if the function is called by something else" do
    code = """
    def applied, do: apply(Repo, :transaction, [&Provider.call/0])
    def mapped, do: Enum.map([&Provider.call/0], &Repo.transaction/1)
    def nested, do: Repo.transaction(fn -> Repo.transaction(&Provider.call/0) end)
    def spawned, do: spawn(fn -> Repo.transaction(&Provider.call/0) end)
    """

    assert violations(code) |> Keyword.keys() |> Enum.uniq() ==
             [:applied, :mapped, :nested, :spawned]
  end

  test "are found if nothing is inferred for the function" do
    protocol = """
    defprotocol Runs do
      def go(x, f)
    end
    defimpl Runs, for: Atom do
      def go(_, f), do: f.()
    end
    """

    for {code, function, options} <- [
          {"Repo.transaction(f)", "Repo.transaction/1", [assume: [{"Repo", [:net]}]]},
          {"send(self(), f)", ":erlang.send/2", []},
          {"spawn(f)", ":erlang.spawn/1", []},
          {"Runs.go(:a, f)", "Runs.go/2", []}
        ] do
      code = """
      def known, do: (f = &Provider.call/0; #{code})
      def through, do: through(&Provider.call/0)
      defp through(f), do: #{code}
      def none, do: (f = fn -> 1 end; #{code})
      def outside, do: (f = fn -> 1 end; Provider.call(); #{code})
      """

      rules = [{function, callbacks: [deny: [:provider]]}]
      expected = [known: :provider, through: :provider]
      assert violations(code, rules, options, protocol) == expected, function
    end
  end

  test "are found if it is forgotten which one is used where" do
    fields = Enum.map_join(1..40, ", ", &"f#{&1}: &Provider.call/0")
    calls = Enum.map_join(1..39, "; ", &"m.f#{&1}.()")

    code = """
    def many, do: go(%{#{fields}})
    defp go(m), do: (#{calls}; Repo.transaction(m.f40))
    def none, do: only_calls(%{#{fields}})
    defp only_calls(m), do: (#{calls}; m.f40.())
    """

    assert violations(code) == [many: :provider]

    # Unknown code may call one of these functions with the other one.
    unknown = "apply(:ets.first(:a), :ets.first(:a), [f])"

    code = """
    def one, do: run(&Provider.call/0)
    defp run(f), do: (#{unknown}; Repo.transaction(f))
    def two, do: Missing.run({fn f -> Repo.transaction(f) end, &Provider.call/0})
    def none, do: Missing.run({fn f -> f.() end, &Provider.call/0})
    """

    assert violations(code) == [one: :provider, two: :provider]
  end

  test "of deferred work count where it is run" do
    code = """
    def build, do: [first: fn -> 1 end, second: fn -> Provider.call() end]
    def run, do: Repo.transaction(fn -> Enum.each(build(), fn {_, step} -> step.() end) end)
    def outside, do: Enum.each(build(), fn {_, step} -> step.() end)
    """

    assert violations(code) == [run: :provider]
  end

  test "rules for callbacks do not change others" do
    rules = [{"Repo.transaction/1", deny: [:provider], callbacks: [deny: [:io]]}]
    assert violations("def run, do: Repo.transaction(&Provider.call/0)", rules) == []

    options = options(compile(@code), effects: [provider: []])
    rules = [{"Repo.transaction/1", callbacks: [deny: :all]}, {"Provider", deny: [:provider]}]
    assert [%{callback?: false}] = Ineffective.check([Provider], rules, options)
  end

  test "invalid rules raise" do
    options = options(compile(@code), effects: [provider: []])

    for rule <- [
          {"Repo", callbacks: [deny: [:provider]]},
          {"Repo.transaction/3", callbacks: [deny: [:provider]]},
          {"Repo.transaction/1", callbacks: [deny: [:provder]]},
          {"Repo.transaction/1", callbacks: [refuse: [:provider]]},
          {"Repo.transaction/1", callbacks: :provider}
        ] do
      assert_raise ArgumentError, fn -> Ineffective.check([Repo], [rule], options) end
    end
  end

  describe "if the structure of a value is lost, calling" do
    @returned """
    defmodule Target do
      defstruct [:a]
      def run, do: File.rm!("a")
    end

    defmodule Maker do
      def target, do: Target
      def maker, do: Maker
      def fun, do: fn -> Target end
    end

    defimpl String.Chars, for: Target do
      def to_string(_), do: File.read!("a")
    end
    """

    for {name, result, argument, use} <- [
          {"a module returned by a callback", "x.(1)", "fn _ -> Target end", "y.run()"},
          {"a module returned by a module", "x.target()", "Maker", "y.run()"},
          {"what several modules return", "x.maker().target()", "Maker", "y.run()"},
          {"what several callbacks return", "x.(1).(2)", "fn _ -> fn _ -> Target end end",
           "y.run()"},
          {"what a module from a callback returns", "x.(1).target()", "fn _ -> Maker end",
           "y.run()"},
          {"what a callback from a module returns", "x.fun().()", "Maker", "y.run()"},
          {"a protocol with a returned struct", "x.(1)", "fn _ -> %Target{} end", "to_string(y)"},
          {"a returned function", "x.(1)", "fn _ -> &Target.run/0 end", "y.()"},
          {"a returned module, name and arguments", "x.(1)", "fn _ -> {Target, :run, []} end",
           "with({m, f, a} <- y, do: apply(m, f, a))"}
        ] do
      test "#{name} has its effects" do
        code = """
        def run do
          {{{{{{{{y}}}}}}}} = nested(#{unquote(argument)})
          #{unquote(use)}
        end

        def nested(x), do: {{{{{{{{#{unquote(result)}}}}}}}}}
        """

        assert :fs in effects(code, @returned)
      end
    end

    test "a function with another one has the effects of both" do
      code = """
      def run do
        {{{{{{{{y}}}}}}}} = nested(fn f -> f.() end)
        y.(fn -> File.rm!("a") end)
      end

      def nested(x), do: {{{{{{{{x}}}}}}}}
      """

      assert :fs in effects(code)
    end

    test "a function with a struct has the effects of its protocols" do
      code = """
      def run do
        {{{{{{{{y}}}}}}}} = nested(fn x -> to_string(x) end)
        y.(%Target{})
      end

      def nested(x), do: {{{{{{{{x}}}}}}}}
      """

      assert :fs in effects(code, @returned)
    end

    test "what a parameter returns has the effects known by the caller" do
      code = """
      def run, do: call_returned(fn _ -> Target end)

      def call_returned(x) do
        {{{{{{{{y}}}}}}}} = nested(x)
        y.run()
      end

      def nested(x), do: {{{{{{{{x.(1)}}}}}}}}
      """

      assert :fs in effects(code, @returned)
    end

    test "what the result of a callback returns has its effects" do
      code = """
      def run do
        {{{{{{{{x}}}}}}}} = returned(fn _ -> Maker end)
        {{{{{{{{y}}}}}}}} = target(x)
        y.run()
      end

      def returned(x), do: {{{{{{{{x.(1)}}}}}}}}
      def target(x), do: {{{{{{{{x.target()}}}}}}}}
      """

      assert :fs in effects(code, @returned)
    end
  end

  describe "if the structure of a value is lost, a function in it" do
    @given """
    defmodule Target do
      def run, do: File.rm!("a")
      def fun, do: &Target.run/0
      def target, do: Target
      def pure, do: :ok
    end
    """

    @lost """
    def lost(x), do: (with {{{{{{{{x}}}}}}}} <- nested(x), do: x)
    def nested(x), do: {{{{{{{{x}}}}}}}}
    """

    for {name, callback, arguments} <- [
          {"a module", "fn m -> m.run() end", "Target"},
          {"a module with a module", "fn m -> m.target().run() end", "Target"},
          {"a module with a function", "fn m -> m.fun().() end", "Target"},
          {"a name", "fn f -> apply(Target, f, []) end", ":run"},
          {"a module and a name", "fn m, f -> apply(m, f, []) end", "Target, :run"},
          {"a module, a name and arguments", "fn {m, f, a} -> apply(m, f, a) end",
           "{Target, :run, []}"},
          {"a function with a module", "fn f -> f.() end", "call_module(Target)"},
          {"a function with a name", "fn f -> f.() end", "call_name({Target, :run, []})"}
        ] do
      test "calls #{name} it is given" do
        code = """
        def run, do: lost(#{unquote(callback)}).(#{unquote(arguments)})
        def call_module(m), do: fn -> m.run() end
        def call_name({m, f, a}), do: fn -> apply(m, f, a) end
        """

        assert_called(effects(@lost <> code, @given))
      end
    end

    test "calls a module that depends on the caller" do
      code = """
      def run, do: call(Target)
      def call(x), do: lost(fn m -> m.run() end).(x)
      """

      assert_called(effects(@lost <> code, @given))
    end

    test "may return a function of a module it is given" do
      code = """
      def run, do: call(Target).()
      def call(x), do: lost(fn m -> m.fun() end).(x)
      """

      assert_called(effects(@lost <> code, @given))
    end

    test "may return a function of a module it calls in many ways" do
      code = """
      def run, do: call(Many).()
      def call(x), do: lost(fn m -> [m.a(), m.b(), m.c(), m.d(), m.fun()] |> List.last() end).(x)
      """

      many = """
      defmodule Many do
        def a, do: 1
        def b, do: 1
        def c, do: 1
        def d, do: 1
        def fun, do: fn -> File.rm("a") end
      end
      """

      labels = effects(@lost <> code, many)
      assert :fs in labels or :dynamic in labels
    end

    test "only calls what it names" do
      code = "def run, do: lost(fn m -> m.pure() end).(Target)"
      assert effects(@lost <> code, @given) == []
    end

    test "is dynamic if many modules could be meant" do
      modules = for i <- 1..5, do: "defmodule T#{i}, do: def(go, do: File.rm!(\"a\"))\n"
      code = "def run, do: lost(fn {_, m} -> m.go() end).({[T1, T2, T3, T4, T5], T1})"
      assert :dynamic in effects(@lost <> code, Enum.join(modules))
    end

    # It may be uncertain if only a name is known.
    defp assert_called(effects), do: assert(:fs in effects, "missed in #{inspect(effects)}")
  end

  describe "a function carried by an exception" do
    for {name, raise, pattern} <- [
          {"thrown", "throw({:found, x})", ":throw, {:found, x}"},
          {"given to exit", "exit({:found, x})", ":exit, {:found, x}"},
          {"raised", "raise Failure, x: &Target.run/0", ":error, %Failure{x: x}"}
        ] do
      test "has its effects if it is #{name}" do
        code = """
        def run do
          fail(&Target.run/0)
        catch
          #{unquote(pattern)} -> x.()
        end

        def fail(x), do: (_ = x; #{unquote(raise)})
        """

        assert :fs in effects(
                 code,
                 @given <> "defmodule Failure, do: defexception([:x, message: \"\"])"
               )
      end
    end

    for {name, body} <- [
          {"thrown", "throw(%Shown{})"},
          {"found by its caller", "pass(%Shown{})"},
          {"thrown by a callback", "Enum.each([1], fn _ -> throw(%Shown{}) end)"},
          {"raised", "raise(Failure, x: %Shown{})"},
          {"given to exit", "exit(%Shown{})"}
        ] do
      test "has the effects of its protocols where it is caught if it is #{name}" do
        code = """
        def run do
          #{unquote(body)}
        catch
          _, %{x: x} -> to_string(x)
          _, x -> to_string(x)
        end

        def pass(x), do: throw(x)
        """

        others = """
        defmodule Failure, do: defexception([:x, message: ""])
        defmodule Shown, do: defstruct([:a])
        defimpl String.Chars, for: Shown do
          def to_string(_), do: File.rm!("a")
        end
        """

        assert :fs in effects(code, others)
      end
    end

    test "is called by what it is given to where it is caught" do
      code = """
      def run, do: (try do throw(Target) catch x -> lost(fn m -> m.run() end).(x) end)
      """

      assert :fs in effects(@lost <> code, @given)
    end

    test "has no effects if it is only a name" do
      assert effects("def run, do: exit({:noproc, {Target, :run, []}})", @given) == [:exit]
    end
  end
end
