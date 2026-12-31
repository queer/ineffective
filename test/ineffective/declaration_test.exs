defmodule Ineffective.DeclarationTest do
  use Ineffective.EffectCase, async: false

  @billing """
  defmodule Billing do
    use Ineffective

    @effect :billing
    def charge(x), do: x

    def free(x), do: x
  end
  """

  # The effects of all functions named `run` or `run_*` in `Sample`, or of `Sample.run/0`.
  defp infer(code, others \\ "", options \\ []) do
    modules = compile("#{others}\ndefmodule Sample do\n#{code}\nend")

    %{{Sample, :run, 0} => effects} =
      Ineffective.infer([{Sample, :run, 0}], options(modules, options))

    effects.labels |> Map.keys() |> Enum.sort()
  end

  defp check(code, rules, options \\ []) do
    modules = compile(code)

    for violation <-
          Ineffective.check(Keyword.keys(modules), rules, options(modules, options)),
        do: {violation.function, violation.effect, violation.site}
  end

  describe "effects declared in code" do
    test "propagate to callers" do
      assert infer("def run, do: Billing.charge(1)", @billing) == [:billing]
      assert infer("def run, do: Billing.free(1)", @billing) == []
      assert infer("def run, do: a()\ndefp a, do: Billing.charge(1)", @billing) == [:billing]
    end

    test "propagate through everything other effects do" do
      for call <- [
            "Enum.map([1], &Billing.charge/1)",
            "Enum.each([1], fn x -> Billing.charge(x) end)",
            "apply(Billing, :charge, [1])",
            "(m = Billing; m.charge(1))",
            "[1] |> Stream.map(&Billing.charge/1) |> Enum.to_list()",
            "(try do Billing.charge(1) rescue _ -> 1 catch _, _ -> 1 end)",
            "Map.get(%{a: &Billing.charge/1}, :a).(1)"
          ] do
        assert without_raise(infer("def run, do: #{call}", @billing)) == [:billing], call
      end

      assert :billing in infer("def run, do: spawn(fn -> Billing.charge(1) end)", @billing)
      assert :billing in infer("def run, do: Task.start(Billing, :charge, [1])", @billing)
    end

    test "add to those that are inferred" do
      code = """
      use Ineffective
      @effect [:billing, :audit]
      def run, do: :erlang.display(1)
      """

      assert infer(code) == [:audit, :billing, :io]
    end

    test "work for private functions, several clauses, defaults, guards and delegates" do
      for definition <- [
            "@effect :a\ndefp f(x), do: x",
            "@effect :a\ndefp f(1), do: 1\ndefp f(x), do: x",
            "defp f(1), do: 1\n@effect :a\ndefp f(x), do: x",
            "@effect :a\ndefp f(x, y \\\\ 1), do: x + y",
            "@effect :a\ndefp f(x, y \\\\ 1)\ndefp f(x, y), do: x + y",
            "@effect :a\ndefp f(x) when is_list(x), do: x",
            "@effect :a\ndefdelegate f(x), to: String, as: :upcase",
            "@effect :a\n@doc \"documented\"\n@spec f(term) :: term\ndef f(x), do: x"
          ] do
        assert infer("use Ineffective\n#{definition}\ndef run, do: f(1)") == [:a], definition
      end
    end

    test "only apply to the next function" do
      code = """
      use Ineffective
      @effect :a
      def f(x), do: x
      def g(x), do: x
      def run, do: g(1)
      """

      assert infer(code) == []
    end

    test "are not lost if the function is inlined" do
      for option <- ["{:inline, f: 1}", ":inline", "[:inline, {:inline, f: 1}]"] do
        code = """
        use Ineffective
        @compile #{option}
        @effect :a
        def f(x), do: x
        def run, do: f(1)
        """

        assert infer(code) == [:a], option
      end
    end

    test "are ignored if they are invalid and belong to a dependency" do
      others = """
      defmodule Dependency do
        Module.register_attribute(__MODULE__, :ineffective, persist: true)
        @ineffective [:other, {{:f, 0}, :a, []}, {{:f, 0}, [:b], []}]
        def f, do: 1
      end
      """

      assert infer("def run, do: Dependency.f()", others) == [:b]
    end

    test "of a protocol apply to all of its implementations" do
      protocol = """
      defprotocol Notify do
        use Ineffective
        @effect :notify
        def send(x)
      end
      defimpl Notify, for: Integer do
        def send(x), do: x
      end
      """

      assert infer("def run, do: Notify.send(1)", protocol) == [:notify]
      assert infer("def run, do: Enum.map([1], &Notify.send/1)", protocol) == [:notify]
      assert :notify in infer("def run, do: Notify.send(Process.get(:a))", protocol)
    end

    test "of an implementation only apply to that one" do
      protocol = """
      defprotocol Notify do
        def send(x)
      end
      defimpl Notify, for: Integer do
        use Ineffective
        @effect :notify
        def send(x), do: x
      end
      defimpl Notify, for: Atom do
        def send(x), do: x
      end
      """

      assert infer("def run, do: Notify.send(1)", protocol) == [:notify]
      assert infer("def run, do: Notify.send(:a)", protocol) == []
    end

    test "work in Erlang" do
      forms =
        for line <- [
              "-module(billing).",
              "-export([charge/1, free/1]).",
              "-compile({inline, [internal/1]}).",
              "-ineffective({{internal, 1}, [billing], []}).",
              "-ineffective({{other, 1}, [other], []}).",
              "charge(X) -> internal(X).",
              "free(X) -> X.",
              "internal(X) -> X.",
              "other(X) -> X."
            ] do
          {:ok, tokens, _} = line |> String.to_charlist() |> :erl_scan.string()
          {:ok, form} = :erl_parse.parse_form(tokens)
          form
        end

      {:ok, module, binary, _} = :compile.forms(forms, [:debug_info, :return])
      ids = [{module, :charge, 1}, {module, :free, 1}]
      result = Ineffective.infer(ids, modules: [{module, binary}])
      assert Enum.map(ids, &Map.keys(result[&1].labels)) == [[:billing], []]
    end

    test "do not change what the module does or depends on" do
      [{Billing, binary}] = compile(@billing)
      {:ok, {_, [imports: imports]}} = :beam_lib.chunks(binary, [:imports])
      refute Enum.any?(imports, fn {module, _, _} -> inspect(module) =~ "Ineffective" end)
    end

    test "must belong to a function" do
      for {code, message} <- [
            {"@effect :a", "not followed by a function"},
            {"@handles :a", "not followed by a function"},
            {"@effect :a\ndefmacro m(x), do: x", "m is a macro"},
            {"@effect \"a\"\ndef f, do: 1", "an atom or a list of atoms"}
          ] do
        error =
          catch_error(Code.compile_string("defmodule Invalid do\nuse Ineffective\n#{code}\nend"))

        assert Exception.message(error) =~ message
      end
    end
  end

  describe "effects declared in the configuration" do
    test "apply to functions, modules and namespaces" do
      others = """
      defmodule Pay do
        def a, do: 1
        def b, do: 1
      end
      defmodule Pay.Sub do
        def c, do: 1
      end
      """

      for {pattern, expected} <- [
            {"Pay.a/0", [true, false, false]},
            {"Pay", [true, true, false]},
            {"Pay.*", [true, true, true]}
          ] do
        found =
          for call <- ["Pay.a()", "Pay.b()", "Pay.Sub.c()"],
              do: infer("def run, do: #{call}", others, effects: [billing: [pattern]]) != []

        assert found == expected, pattern
      end
    end

    test "add to those of built-in, inlined and assumed functions" do
      for {pattern, call, expected} <- [
            {":erlang.display/1", ":erlang.display(1)", [:custom, :io]},
            {":ets.lookup/2", ":ets.lookup(:a, 1)", [:custom, :state]},
            {"Enum.sort/1", "Enum.sort([1])", [:custom]},
            {"Enum.map/2", "Enum.map([1], &:erlang.display/1)", [:custom, :io]},
            {"String.Chars.to_string/1", "to_string(1.0)", [:custom]},
            {"Kernel.send/2", "send(self(), 1)", [:custom, :message, :process]},
            {"System.monotonic_time/0", "System.monotonic_time()", [:custom, :time]},
            {"Process.monitor/1", "Process.monitor(self())", [:custom, :process]},
            {"Process", "Process.monitor(self())", [:custom, :process]},
            {"System", "System.monotonic_time()", [:custom, :time]}
          ] do
        assert infer("def run, do: #{call}", "", effects: [custom: [pattern]]) == expected,
               pattern
      end

      options = [effects: [custom: ["Billing.free/1"]], assume: [{"Billing", [:net]}]]
      assert infer("def run, do: Billing.free(1)", @billing, options) == [:custom, :net]
    end

    # Calls of these are compiled into something else. With literals, they would be evaluated by the compiler.
    test "are not lost for rewritten functions" do
      for {pattern, call} <- [
            {"Float.to_charlist/1", "Float.to_charlist(x)"},
            {"Float.to_string/1", "Float.to_string(x)"},
            {"Kernel.is_map_key/2", "is_map_key(x, 1)"},
            {"Map.delete/2", "Map.delete(x, 1)"},
            {"Map.fetch/2", "Map.fetch(x, 1)"},
            {"Map.fetch!/2", "Map.fetch!(x, :a)"},
            {"Map.has_key?/2", "Map.has_key?(x, 1)"},
            {"Map.put/3", "Map.put(x, 1, 2)"},
            {"Map.replace!/3", "Map.replace!(x, :a, 2)"},
            {"Port.monitor/1", "Port.monitor(:a)"},
            {"Process.group_leader/2", "Process.group_leader(self(), self())"},
            {"Process.monitor/2", "Process.monitor(self(), [])"},
            {"Tuple.delete_at/2", "Tuple.delete_at(x, 0)"},
            {"Tuple.duplicate/2", "Tuple.duplicate(1, 2)"},
            {"Tuple.insert_at/3", "Tuple.insert_at(x, 0, 2)"}
          ] do
        found =
          infer("def run, do: f(Process.get(:x))\ndefp f(x), do: {x, #{call}}", "",
            effects: [custom: [pattern]]
          )

        assert :custom in found, pattern
      end
    end

    test "apply to modules without debug info" do
      [{module, binary}] = compile("defmodule Native do\ndef hash(x), do: x\nend")
      {:ok, stripped} = :beam_lib.strip(binary) |> then(fn {:ok, {_, b}} -> {:ok, b} end)
      sample = compile("defmodule Sample do\ndef run, do: Native.hash(1)\nend")

      options = options([{module, stripped} | sample], effects: [custom: ["Native"]])
      %{{Sample, :run, 0} => effects} = Ineffective.infer([{Sample, :run, 0}], options)

      assert effects.labels |> Map.keys() |> Enum.sort() == [:custom, :unavailable]
    end

    test "are available for assumptions" do
      options = [effects: [billing: []], assume: [{"Billing", [:billing]}]]
      assert infer("def run, do: Billing.free(1)", @billing, options) == [:billing]
    end

    test "raise if they are invalid" do
      for options <- [
            [effects: [:billing]],
            [effects: [billing: "Billing"]],
            [effects: [billing: [Billing]]],
            [effects: [billing: ["*"]]],
            [effects: [billing: ["Bling.charge/1"]]],
            [effects: [billing: ["Billing.charge/2"]]],
            [effects: [billing: ["Bling.*"]]],
            [effects: [billing: ["Kernel.elem/2"]]],
            [effects: [billing: ["Kernel.put_elem/3"]]],
            [effects: [billing: ["MapSet"]]],
            [effects: [billing: [":maps.get/3"]]],
            [effects: [all: ["Billing"]]],
            [handles: [billing: ["Billing"]]],
            [handles: [dynamic: ["Billing"]]],
            [assume: [{"Billing", [:billing]}]]
          ] do
        assert_raise ArgumentError, fn -> infer("def run, do: 1", @billing, options) end
      end
    end
  end

  describe "handled effects" do
    @repo """
    defmodule Repo do
      use Ineffective

      @effect :in_transaction
      def lock(x), do: :erlang.display(x)

      @handles :in_transaction
      def transaction(fun), do: fun.()
    end
    """

    test "do not reach the caller" do
      assert infer("def run, do: Repo.lock(1)", @repo) == [:in_transaction, :io]
      assert infer("def run, do: Repo.transaction(fn -> Repo.lock(1) end)", @repo) == [:io]

      code = "def run, do: go(fn -> Repo.lock(1) end)\ndefp go(f), do: Repo.transaction(f)"
      assert infer(code, @repo) == [:io]
    end

    test "are only handled within the call" do
      code = "def run, do: Repo.transaction(fn -> fn -> Repo.lock(1) end end).()"
      assert infer(code, @repo) == [:in_transaction, :io]

      code = "def run, do: Repo.transaction(fn -> Repo.lock(1) end) && Repo.lock(1)"
      assert infer(code, @repo) == [:in_transaction, :io]
    end

    test "do not hide the same effect of another argument" do
      others = """
      defmodule Both do
        def both(f, g), do: Repo.transaction(f) && g.()
        def many(m), do: Repo.transaction(m.a) && #{Enum.map_join(1..12, " && ", &"m.b#{&1}.()")}
      end
      """

      lock = "fn -> Repo.lock(1) end"
      none = "fn -> 1 end"
      assert infer("def run, do: Both.both(#{lock}, #{none})", @repo <> others) == [:io]

      assert infer("def run, do: Both.both(#{none}, #{lock})", @repo <> others) ==
               [:in_transaction, :io]

      # So many that they are merged.
      fields = Enum.map_join(1..12, ", ", &"b#{&1}: #{if &1 == 7, do: lock, else: none}")

      assert infer("def run, do: Both.many(%{a: #{none}, #{fields}})", @repo <> others) ==
               [:in_transaction, :io]
    end

    test "leave unknown code unknown" do
      code = "def run, do: Repo.transaction(Process.get(:a))"
      assert infer(code, @repo) == [:hook, :state]

      code = "def run, do: Repo.transaction(&Missing.go/0)"
      assert infer(code, @repo) == [:unavailable]
    end

    test "can be declared in the configuration" do
      code = "def run, do: go(fn -> Billing.charge(1) end)\ndef go(f), do: f.()"
      options = [effects: [billing: []], handles: [billing: ["Sample.go/1"]]]
      assert infer(code, @billing, options) == []
    end

    test "are part of the signature" do
      modules = compile(@repo)
      id = {Repo, :transaction, 1}
      %{^id => effects} = Ineffective.infer([id], options(modules))

      assert Ineffective.Report.signature(id, effects) =~
               "calling argument 1, except for :in_transaction"
    end
  end

  describe "rules" do
    @shop @billing <>
            """
            defmodule Shop.Cart do
              def pay(x), do: Billing.charge(x)
              def total(x), do: x
            end
            """

    test "deny effects of a project" do
      options = [effects: [billing: []]]
      call = {{Shop.Cart, :pay, 1}, :billing, {"sample.ex", 10}}
      declared = {{Billing, :charge, 1}, :billing, {"sample.ex", 5}}

      assert check(@shop, [{"Shop.*", deny: [:billing]}], options) == [call]
      assert check(@shop, [{"Shop.*", deny: :all}], options) == [call]
      assert check(@shop, [{"Shop.*", deny: :all, allow: [:billing]}], options) == []
      assert check(@shop, [{"*", deny: [:billing]}], options) == [declared]

      rules = [{"*", deny: [:billing]}, {"Billing", allow: [:billing]}]
      assert check(@shop, rules, options) == [call]
    end

    test "also deny what is not known then" do
      for {call, effect} <- [
            {"apply(:ets.first(:a), :ets.first(:a), [1])", :dynamic},
            {"Missing.go()", :unavailable}
          ] do
        code = "defmodule Shop.Cart do\ndef pay, do: #{call}\nend"

        assert [{_, ^effect, _}] =
                 check(code, [{"Shop.*", deny: [:billing]}], effects: [billing: []])
      end
    end

    test "deny effects which are not listed with :all" do
      others = Ineffective.Native.labels()
      code = "defmodule Shop.Cart do\ndef pay, do: Missing.go()\nend"
      rules = [{"Shop.*", deny: :all, allow: others -- Ineffective.Native.uncertain()}]
      assert [{_, :unavailable, _}] = check(code, rules)
    end

    test "raise for unknown effects in rules and code" do
      assert_raise ArgumentError, ~r/unknown effect :biling/, fn ->
        check(@shop, [{"Shop.*", deny: [:biling]}], effects: [billing: []])
      end

      assert_raise ArgumentError, ~r/unknown effect :billing for "Billing.charge\/1"/, fn ->
        check(@shop, [{"Shop.*", deny: :all}])
      end
    end

    test "violations are explained" do
      modules = compile(@shop)
      options = options(modules, effects: [billing: []])
      [violation] = Ineffective.check([Shop.Cart], [{"Shop.*", deny: [:billing]}], options)
      text = Ineffective.Report.explain(violation.function, violation.origin)
      assert text =~ "Shop.Cart.pay/1 calls Billing.charge/1 (sample.ex:10)"
      assert text =~ "Billing.charge/1 is declared to have the effect (sample.ex:5)"
    end
  end
end
