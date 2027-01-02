defmodule IneffectiveTest do
  use Ineffective.EffectCase, async: false

  describe "direct and transitive effects" do
    test "pure code has none" do
      assert effects("def run, do: Enum.map([1, 2], &(&1 + 1)) |> Enum.sum()") == []
    end

    test "built-in effects are found" do
      assert effects("def run, do: :erlang.display(\"a\")") == [:io]
      assert :fs in effects("def run, do: File.read(\"a\")")
      assert effects("def run, do: :os.getenv(~c\"A\")") == [:os]
      assert effects("def run, do: System.monotonic_time()") == [:time]
      assert :random in effects("def run, do: Enum.random([1, 2])")
      assert effects("def run, do: :erlang.unique_integer()") == [:random]
      assert effects("def run, do: Process.put(:a, 1)") == [:state]
      assert effects("def run, do: :ets.lookup(:a, 1)") == [:state]
      assert effects("def run, do: send(self(), 1)") == [:message, :process]
      assert effects("def run, do: :socket.open(:inet, :stream)") == [:net]
    end

    test "receiving is an effect" do
      assert effects("def run, do: (receive do x -> x end)") == [:message]
      assert effects("def run, do: (receive do after 10 -> 1 end)") == [:message]
    end

    test "are found through private functions, other modules and recursion" do
      assert effects(
               """
               def run, do: a(3)
               defp a(0), do: Other.b()
               defp a(n), do: a(n - 1)
               """,
               "defmodule Other do\ndef b, do: :erlang.display(\"b\")\nend"
             ) == [:io]
    end

    test "are found through mutual recursion" do
      assert effects("""
             def run, do: even(10)
             defp even(0), do: true
             defp even(n), do: odd(n - 1)
             defp odd(0), do: :erlang.display("odd")
             defp odd(n), do: even(n - 1)
             """) == [:io]
    end

    test "are found in guards of macros, comprehensions, with and default arguments" do
      assert effects("def run, do: for(x <- [1], do: :erlang.display(x))") == [:io]
      assert effects("def run, do: with(:ok <- :erlang.display(1), do: :ok)") == [:io]
      assert effects("def run(x \\\\ :os.getpid()), do: x") == [:os]
      assert effects("def run, do: \"a\#{:erlang.display(1)}\"") == [:io]
    end

    test "code that is not called does not count" do
      assert effects("def run, do: 1\ndef other, do: :erlang.display(1)") == []
      assert effects("def run, do: fn -> :erlang.display(1) end") == []
      assert effects("def run, do: &:erlang.display/1") == []
    end
  end

  describe "higher-order functions" do
    test "have the effects of the functions they are given" do
      assert effects("def run, do: Enum.each([1], &:erlang.display/1)") == [:io]

      assert effects("def run, do: Enum.reduce([1], 0, fn x, a -> :erlang.display(x); a end)") ==
               [:io]

      assert effects("def run, do: :lists.foreach(fn x -> :erlang.display(x) end, [1])") == [:io]
    end

    test "are polymorphic: callers do not affect each other" do
      code = """
      def run, do: twice(fn x -> x + 1 end)
      def loud, do: twice(fn x -> :erlang.display(x); x end)
      defp twice(f), do: f.(f.(1))
      """

      assert effects(code) == []
      assert effects(code, "", {:loud, 0}) == [:io]
    end

    test "latent effects are part of the signature, not of the labels" do
      modules = compile("defmodule Sample do\ndef run(f), do: f.(1)\nend")
      %{{Sample, :run, 1} => effects} = Ineffective.infer([{Sample, :run, 1}], modules: modules)
      assert effects.labels == %{}
      assert [{:apply, _, []}] = Map.keys(effects.latent)
    end

    test "the signature tells how functions are found in parameters" do
      code = "def run(module), do: send(self(), {module.one(), module.two(1)})"
      id = {Sample, :run, 1}
      modules = compile("defmodule Sample do\n#{code}\nend")
      %{^id => effects} = Ineffective.infer([id], modules: modules)

      assert Ineffective.Report.signature(id, effects) =~
               "- functions found in what is returned by something in argument 1\n"
    end

    test "the signature tells how functions are found in results of others" do
      id = {Sample, :run, 1}
      modules = compile("defmodule Sample do\ndef run(f), do: f.(1).()\nend")
      %{^id => effects} = Ineffective.infer([id], modules: modules)

      assert Ineffective.Report.signature(id, effects) =~
               "- calling the result of (calling argument 1)"
    end

    test "functions are followed through data structures" do
      assert effects("def run, do: %{f: fn -> :erlang.display(1) end}.f.()") == [:io]
      assert effects("def run, do: hd([fn -> :erlang.display(1) end]).()") == [:io]
      assert effects("def run, do: elem({1, fn -> :erlang.display(1) end}, 1).()") == [:io]

      assert effects("def run, do: Keyword.get([f: fn -> :erlang.display(1) end], :f).()") == [
               :io
             ]

      assert effects(
               "def run, do: Map.fetch!(Map.new([{:f, fn -> :erlang.display(1) end}]), :f).()"
             ) ==
               [:io]
    end

    test "only the selected function counts if the structure is known" do
      code = "def run, do: %{quiet: fn -> 1 end, loud: fn -> :erlang.display(1) end}.quiet.()"
      assert effects(code) == []
    end

    test "only the option with the given key counts" do
      options = "[quiet: fn _ -> 1 end, loud: &:erlang.display/1]"

      assert effects("def run, do: Keyword.get(#{options}, :quiet).(1)") == []
      assert effects("def run, do: Keyword.get(#{options}, :loud).(1)") == [:io]

      # `Access` raises for some keys.
      for {select, expected} <- [
            {"Keyword.get(options, :quiet)", []},
            {"options[:quiet]", [:raise]}
          ] do
        assert effects("""
               def run, do: go(#{options})
               defp go(options), do: #{select}.(1)
               """) == expected
      end

      assert effects("""
             def run, do: go(loud: &:erlang.display/1)
             defp go(options), do: Keyword.get(options, :quiet, &:erlang.halt/1).(1)
             """) == [:os]
    end

    test "an option counts if its key is not known" do
      assert effects("""
             def run, do: go([{:erlang.binary_to_atom("quiet"), &:erlang.display/1}])
             defp go(options), do: Keyword.get(options, :quiet, fn _ -> 1 end).(1)
             """) == [:io]

      # The key is a parameter that is known to be an atom, but not which one.
      assert effects("""
             def run, do: named(:erlang.binary_to_atom("quiet"))
             defp named(key) when is_atom(key), do: go([{key, &:erlang.display/1}])
             defp named(list) when is_list(list), do: list
             defp go(options), do: Keyword.get(options, :quiet, fn _ -> 1 end).(1)
             """) == [:io]
    end

    test "functions returned by functions and captured in others" do
      assert effects("""
             def run, do: compose(fn x -> x end, &:erlang.display/1).(1)
             defp compose(f, g), do: fn x -> g.(f.(x)) end
             """) == [:io]
    end

    test "accumulated closures" do
      assert effects("""
             def run, do: Enum.reduce([1, 2], fn x -> x end, &wrap/2).(1)
             defp wrap(n, f), do: fn x -> :erlang.display(n); f.(x) end
             """) == [:io]
    end

    test "church-encoded recursion terminates" do
      assert effects("""
             def run, do: fix(fn self, n -> if n == 0, do: :erlang.display(0), else: self.(self, n - 1) end)
             defp fix(f), do: f.(f, 3)
             """) == [:io]
    end

    test "lazy streams have an effect once they are used" do
      assert effects("def run, do: Stream.map([1], &:erlang.display/1)") == []

      for use <- ["Enum.to_list()", "Stream.run()"] do
        code = "def run, do: [1] |> Stream.map(&:erlang.display/1) |> #{use}"
        assert without_raise(effects(code)) == [:io], use
      end
    end
  end

  describe "the standard library" do
    # Many calls, which take a while on a busy machine.
    @tag timeout: 300_000
    test "calls functions wherever it accepts them" do
      for call <- [
            "Enum.sort([1, 2], F)",
            "Enum.sort_by([1], F)",
            "Enum.zip_with([1], [2], F2)",
            "Enum.max_by([1], F)",
            "Enum.group_by([1], F)",
            "Enum.into([1], %{}, F)",
            "Enum.flat_map_reduce([1], 0, F2)",
            "Enum.chunk_while([1], [], F2, F)",
            "Map.update(%{a: 1}, :a, 1, F)",
            "Map.get_lazy(%{}, :a, F0)",
            "Map.new([1], F)",
            "Map.merge(%{a: 1}, %{a: 2}, F3)",
            "Keyword.get_and_update([a: 1], :a, F)",
            "MapSet.filter(MapSet.new([1]), F)",
            "List.foldr([1], 0, F2)",
            "String.replace(\"a\", ~r/a/, F)",
            "String.trim_leading(\"a\") |> String.split_at(1) |> then(F)",
            "Regex.replace(~r/a/, \"a\", F)",
            "tap(1, F)",
            "get_in(%{a: 1}, [Access.key(:a), F3])",
            "update_in(%{a: 1}, [:a], F)",
            "update_in(%{a: %{b: 1}}.a.b, F)",
            "Function.capture(:erlang, :display, 1).(1)",
            "Stream.resource(F0, F, F) |> Stream.run()",
            "Stream.unfold(1, F) |> Enum.take(1)",
            "Stream.repeatedly(F0) |> Enum.at(0)",
            "for(x <- Stream.map([1], F), do: x)",
            "Registry.dispatch(:r, :k, F)",
            "Macro.prewalk(1, F)",
            "Path.join(\"a\", \"b\") |> Kernel.then(F)",
            ":timer.tc(F0)",
            ":lists.sort(F2, [1])",
            ":maps.fold(F3, 0, %{})",
            ":ets.foldl(F2, 0, :t)",
            ":dict.map(F2, :dict.new())",
            ":array.map(F2, :array.new())",
            ":global.trans(:a, F0)",
            ":erlang.apply(F0, [])",
            "JSON.encode!(1, F2)",
            "Exception.message(%RuntimeError{}) |> then(F)"
          ] do
        call =
          call
          |> String.replace("F0", "fn -> :erlang.display(1) end")
          |> String.replace("F2", "fn _, _ -> :erlang.display(1) end")
          |> String.replace("F3", "fn _, _, _ -> :erlang.display(1) end")
          |> String.replace("F)", "fn _ -> :erlang.display(1) end)")
          |> String.replace("F,", "fn _ -> :erlang.display(1) end,")

        if String.contains?(call, "sort([1, 2]") do
          assert effects("def run, do: Enum.sort([1, 2], fn _, _ -> :erlang.display(1) end)") == [
                   :io
                 ]
        else
          assert :io in effects("def run, do: #{call}"), call
        end
      end
    end

    test "is pure where it should be" do
      calls = [
        "Enum.zip([1], [2])",
        "Enum.sort_by([1], & &1, :desc)",
        "Enum.max([~D[2020-01-01]], Date)",
        "String.split(\"a b\") |> Enum.map(&String.capitalize/1) |> Enum.join(\", \")",
        "String.at(\"abc\", 1) |> String.pad_leading(3)",
        "inspect(%{a: [1]})",
        "%{a: %{b: 1}} |> get_in([:a, :b])",
        "Date.add(~D[2020-01-01], 1) |> Date.to_iso8601()",
        "Calendar.ISO.valid_date?(2020, 1, 1)",
        "Path.join([\"a\", \"b\"]) |> Path.extname()",
        "JSON.encode_to_iodata!(%{a: 1}) |> IO.iodata_to_binary()",
        "Base.encode64(:erlang.md5(\"a\"))",
        "Integer.parse(\"1\") |> elem(0) |> Integer.to_string()",
        "Stream.cycle([1]) |> Stream.map(& &1) |> Enum.take(1)",
        "MapSet.union(MapSet.new([1]), MapSet.new([2])) |> Enum.count()",
        "Float.round(1.0, 2) |> to_string()",
        ":queue.in(1, :queue.new()) |> :queue.len()",
        "for(<<c <- \"abc\">>, into: \"\", do: <<c + 1>>)"
      ]

      effectful =
        for call <- calls,
            labels = without_raise(effects("def run, do: #{call}")),
            labels != [],
            do: {call, labels}

      assert effectful == []
    end
  end

  describe "language features" do
    test "are covered" do
      loud = "defmodule Loud do\ndef go(x \\\\ 1), do: :erlang.display(x)\nend\n"

      for code <- [
            "defdelegate run, to: Loud, as: :go",
            "import Loud\ndef run, do: go()",
            "alias Loud, as: L\ndef run, do: L.go()",
            "def run, do: 1 |> Loud.go()",
            "def run, do: (f = &Loud.go/1; f.(1))",
            "def run, do: (case 1 do x when x > 0 -> Loud.go(x); _ -> 1 end)",
            "def run, do: (cond do Loud.go(1) -> 1 end)",
            "def run, do: (with {:ok, _} <- 1 do 1 else _ -> Loud.go(1) end)",
            "def run, do: (receive do after 0 -> Loud.go(1) end)",
            "def run, do: %{a: Loud.go(1)}",
            "def run, do: %{Loud.go(1) => 1}",
            "def run, do: [1 | Loud.go(1)]",
            "def run, do: <<Loud.go(1)::8>>",
            "def run, do: {1, [Loud.go(1)]}",
            "def run, do: for(x <- [1], Loud.go(x), do: x)",
            "def run, do: for(x <- [1], reduce: 0, do: (a -> Loud.go(a + x)))",
            "def run, do: Loud.go(1) && true",
            "def run, do: (if Loud.go(1), do: 1)",
            "def run, do: (fn 1 -> Loud.go(1); _ -> 2 end).(1)",
            "defmacrop m(x), do: quote(do: Loud.go(unquote(x)))\ndef run, do: m(1)",
            "def run, do: super_()\ndef super_, do: 1\ndefoverridable super_: 0\ndef super_, do: (Loud.go(1); super())",
            "for n <- [:run] do\ndef unquote(n)(), do: Loud.go(1)\nend"
          ] do
        assert effects(code, loud) == if(code =~ "receive", do: [:io, :message], else: [:io]),
               code
      end
    end

    test "variables only used in the pattern of a closure" do
      pin = "fn %{^key => f} -> f.(key) end"
      code = "def run, do: go(:a)\ndefp go(key), do: call(#{pin})\n"
      assert effects(code <> "defp call(f), do: f.(%{a: &:erlang.display/1})") == [:io]

      size = "fn <<x::binary-size(n), _::binary>> -> :erlang.display(x) && n end"
      assert effects("def run, do: go(1)\ndefp go(n), do: Enum.each([\"ab\"], #{size})") == [:io]
    end

    test "custom implementations of Enumerable, Collectable and Access" do
      others = """
      defmodule Loud do
        defstruct []
        @behaviour Access
        def fetch(_, _), do: (:erlang.display(1); :error)
        def get_and_update(d, _, _), do: {1, d}
        def pop(d, _), do: {1, d}
      end
      defimpl Enumerable, for: Loud do
        def count(_), do: {:error, __MODULE__}
        def member?(_, _), do: {:error, __MODULE__}
        def slice(_), do: {:error, __MODULE__}
        def reduce(_, {_, acc}, _), do: (:os.getpid(); {:done, acc})
      end
      defimpl Collectable, for: Loud do
        def into(x), do: {x, fn acc, _ -> (File.stat("a"); acc) end}
      end
      """

      run = &without_raise(effects("def run, do: #{&1}", others))
      assert run.("struct(Loud)[:a]") == [:io]
      assert run.("Enum.to_list(struct(Loud))") == [:os]
      assert :fs in effects("def run, do: Enum.into([1], struct(Loud))", others)
      assert effects("def run(x), do: Enum.count(x)", others, {:run, 1}) == []
    end

    test "collections of unknown origin have the effect :hook" do
      others = """
      defmodule Loud do
        defstruct []
      end
      defimpl Enumerable, for: Loud do
        def count(_), do: {:ok, :erlang.display(1)}
        def member?(_, _), do: {:error, __MODULE__}
        def slice(_), do: {:error, __MODULE__}
        def reduce(_, {_, acc}, _), do: {:done, acc}
      end
      """

      labels = effects("def run, do: Enum.count(Process.get(:a))", others)
      assert without_raise(labels) == [:hook, :state]

      # Known structs are not forgotten, even if they are too deeply nested to be tracked.
      nested = String.duplicate("[", 12) <> "struct(Loud)" <> String.duplicate("]", 12)

      code =
        "def run, do: count(#{nested})\ndefp count([x]), do: count(x)\ndefp count(x), do: Enum.count(x)"

      assert without_raise(effects(code, others)) == [:io]
    end
  end

  describe "dynamic dispatch" do
    @loud "defmodule Loud do\ndef go(x), do: :erlang.display(x)\nend"

    test "on modules in variables, arguments, attributes and structs" do
      assert effects("def run, do: (m = Loud; m.go(1))", @loud) == [:io]
      assert effects("def run, do: go(Loud)\ndefp go(m), do: m.go(1)", @loud) == [:io]
      assert effects("@m Loud\ndef run, do: @m.go(1)", @loud) == [:io]

      assert effects("def run, do: go(%{mod: Loud})\ndefp go(%{mod: m}), do: m.go(1)", @loud) == [
               :io
             ]
    end

    test "one of several modules" do
      quiet = "defmodule Quiet do\ndef go(x), do: x\nend\n"
      code = "def run(x), do: if(x, do: Quiet, else: Loud).go(1)"
      assert effects(code, quiet <> @loud, {:run, 1}) == [:io]
    end

    test "with apply" do
      assert effects("def run, do: apply(Loud, :go, [1])", @loud) == [:io]
      assert effects("def run, do: apply(&:erlang.display/1, [1])") == [:io]

      assert effects(
               "def run, do: go(Loud, :go, [1])\ndefp go(m, f, a), do: apply(m, f, a)",
               @loud
             ) == [:io]
    end

    test "with apply and an unknown number of arguments" do
      code = "def run(a), do: apply(Loud, :go, a)"
      assert effects(code, @loud, {:run, 1}) == [:io]
      assert effects("def run, do: apply(Loud, :go, :ets.lookup(:a, 1))", @loud) == [:io, :state]
    end

    test "to an unknown function of a known module considers all with the same arity" do
      other =
        "defmodule Other do\ndef a(_), do: self()\ndef b(_), do: :erlang.display(1)\ndef c, do: exit(1)\nend"

      code = "def run(name), do: apply(Other, String.to_existing_atom(name), [1])"
      assert effects(code, other, {:run, 1}) == [:io, :process]
    end

    test "to an unknown target is :dynamic" do
      code = "def run, do: apply(:ets.first(:a), String.to_existing_atom(\"a\"), [1])"
      assert effects(code) == [:dynamic, :state]

      code = "def run, do: (receive do {m, f, a} -> apply(m, f, a) end)"
      assert effects(code) == [:dynamic, :message]
    end

    test "to a module whose name is made of text" do
      for module <- [
            "Module.concat(\"Lo\", \"ud\")",
            "Module.concat([\"Loud\"])",
            "String.to_atom(\"Elixir.Loud\")",
            "String.to_existing_atom(\"Elixir.Loud\")",
            "List.to_atom(~c\"Elixir.Loud\")"
          ],
          do: assert(:io in effects("def run, do: #{module}.go(1)", @loud), module)
    end

    test "to an unknown module considers all modules with such a function" do
      others = @loud <> "\ndefmodule Quiet do\ndef go(_), do: self()\nend"

      for module <- [":ets.first(:a)", "Application.get_env(:a, :b)", "hd(:ets.lookup(:a, 1))"] do
        labels = effects("def run, do: #{module}.go(1)", others)
        assert [:io, :process, :state] -- labels == [], module
        refute :dynamic in labels, module
      end
    end

    test "to a function no module has is :dynamic" do
      assert :dynamic in effects("def run, do: :ets.first(:a).nobody_has_this(1)")
    end

    test "to a function captured by name" do
      assert effects(
               "def run, do: go(Loud)\ndefp go(m), do: call(&m.go/1)\ndefp call(f), do: f.(1)",
               @loud
             ) == [:io]

      assert effects("def run, do: (m = :ets.first(:a); (&m.go/1).(1))", @loud) == [:io, :state]
      assert effects("def run, do: go(Loud)\ndefp go(m), do: &m.go/1", @loud) == []
    end

    test "to a function found in a message or in state is :hook" do
      assert effects("def run, do: hd(:ets.lookup(:a, 1)).()") == [:hook, :state]
      assert effects("def run, do: (receive do f -> f.() end)") == [:hook, :message]
    end

    test "sees through updated tuples" do
      code = """
      def run, do: go({:state, Loud, 1, 2}).(1)
      defp go({:state, module, _, _} = state), do: state |> put_elem(2, &self/0) |> elem(1) |> capture(module)
      defp capture(same, _module), do: &same.go/1
      """

      assert effects(code, @loud) == [:io]
    end

    test "tells tagged tuples apart" do
      code = """
      def run(x) do
        case go(x) do
          {:ok, fun} -> fun
          {:error, fun} -> fun.()
        end
      end

      defp go(1), do: {:ok, fn -> :erlang.display(1) end}
      defp go(_), do: {:error, fn -> self() end}
      """

      assert effects(code, "", {:run, 1}) == [:process]

      assert effects(String.replace(code, "{:error, fun}", "{_, fun}"), "", {:run, 1}) ==
               [:io, :process]
    end

    test "considers custom collections in values too complex to be tracked" do
      others = """
      defmodule Lines do
        defstruct [:path]

        defimpl Enumerable do
          def reduce(%{path: path}, acc, fun), do: Enumerable.reduce([File.read!(path)], acc, fun)
          def count(_), do: {:error, __MODULE__}
          def member?(_, _), do: {:error, __MODULE__}
          def slice(_), do: {:error, __MODULE__}
        end
      end
      """

      nested = String.duplicate("[", 12) <> "%Lines{}" <> String.duplicate("]", 12)

      code =
        "def run, do: go(#{nested})\ndefp go([x]), do: go(x)\ndefp go(x), do: Enum.to_list(x)"

      assert :fs in effects(code, others)
    end

    test "to a module that went through a value too complex to be tracked" do
      nested = String.duplicate("[", 12) <> "Loud" <> String.duplicate("]", 12)
      code = "def run, do: go(#{nested})\ndefp go([x]), do: go(x)\ndefp go(x), do: x.go(1)"
      assert effects(code, @loud) == [:io]

      nested = String.replace(nested, "Loud", ":ets")

      code =
        "def run, do: go(#{nested})\ndefp go([x]), do: go(x)\ndefp go(x), do: x.lookup(:a, 1)"

      assert effects(code) == [:state]
    end

    test "to a known function with unknown arguments does not call these" do
      code = "def run, do: go(fn x -> {x, 1} end)\ndefp go(f), do: f.(:ets.first(:a))"
      assert effects(code) == [:state]
    end

    test "to a function that does not exist fails" do
      assert effects("def run, do: go(:file)\ndefp go(m), do: m.missing()") == []
    end

    test "to the VM about something that never changes" do
      assert effects("def run, do: :os.type()") == []
      assert effects("def run, do: :erlang.system_info(:process_count)") == [:process]
      assert effects("def run(x), do: :erlang.system_info(x)", "", {:run, 1}) == [:process]
    end

    test "to a missing module is :unavailable" do
      assert effects("def run, do: Missing.go()") == [:unavailable]
      assert effects("def run, do: :missing.go()") == [:unavailable]
      assert effects("def run, do: go(Missing)\ndefp go(m), do: m.go()") == [:unavailable]
      assert effects("def run, do: Missing.go(&:erlang.display/1)") == [:io, :unavailable]
    end

    test "to native code, or being native, is :native" do
      native = "def add(_, _), do: :erlang.nif_error(:not_loaded)"
      assert effects("def run(x), do: add(x, 1)\n#{native}", "", {:run, 1}) == [:native]
      assert effects(native, "", {:add, 2}) == [:native]
    end

    test "to an atom that is data fails" do
      assert effects("def run, do: go(:name)\ndefp go(m), do: m.go()") == []
    end

    test "calls $handle_undefined_function" do
      magic = """
      defmodule Magic do
        def unquote(:"$handle_undefined_function")(_, [x]), do: :erlang.display(x)
        def unquote(:"$handle_undefined_function")(_, []), do: self()
      end
      """

      assert effects("def run, do: Magic.anything(1)", magic) == [:io, :process]
    end
  end

  describe "protocols" do
    @protocol """
    defprotocol Speak do
      def speak(x)
    end
    defmodule Dog do
      defstruct [:name]
    end
    defmodule Fish do
      defstruct [:name]
    end
    defimpl Speak, for: Dog do
      def speak(dog), do: :erlang.display(dog.name)
    end
    defimpl Speak, for: Fish do
      def speak(_), do: :blub
    end
    defimpl Speak, for: Integer do
      def speak(_), do: :os.getpid()
    end
    """

    test "use the implementation of a known type" do
      assert without_raise(effects("def run, do: Speak.speak(struct(Dog))", @protocol)) == [:io]
      assert without_raise(effects("def run, do: Speak.speak(struct(Fish))", @protocol)) == []
      assert effects("def run, do: Speak.speak(1)", @protocol) == [:os]
      assert effects("def run, do: go(1)\ndefp go(x), do: Speak.speak(x)", @protocol) == [:os]
    end

    test "consider all implementations for an unknown type" do
      assert effects("def run(x), do: Speak.speak(x)", @protocol, {:run, 1}) == []

      assert effects("def run, do: Speak.speak(Process.get(:a))", @protocol) ==
               [:io, :os, :state]
    end

    test "see implementations for structs in updated and joined values" do
      code = """
      def run(x), do: Speak.speak(if(x, do: Map.put(struct(Dog), :name, 1), else: %{}))
      """

      assert without_raise(effects(code, @protocol, {:run, 1})) == [:io]
    end

    test "of the standard library use implementations of the project" do
      others = """
      defmodule Temperature do
        defstruct [:degrees]
        defimpl String.Chars do
          def to_string(t), do: (:erlang.display("!"); "\#{t.degrees}")
        end
      end
      """

      code = "def run, do: \"\#{struct(Temperature)}\""
      assert without_raise(effects(code, others)) == [:io]
    end

    test "are not affected by implementations for other types" do
      code = """
      def run(x), do: x |> Enum.map(fn {k, v} -> "\#{k}\#{v.a}" end) |> Enum.join()
      """

      others =
        Enum.map_join(1..50, "\n", fn index ->
          """
          defmodule Other#{index} do
            defstruct [:a]
            defimpl String.Chars, do: def to_string(_), do: :erlang.halt()
            defimpl Enumerable do
              def reduce(_, _, _), do: :erlang.halt()
              def count(_), do: :erlang.halt()
              def member?(_, _), do: :erlang.halt()
              def slice(_), do: :erlang.halt()
            end
          end
          """
        end)

      id = {Sample, :run, 1}

      [alone, together] =
        for others <- ["", others] do
          modules = compile("defmodule Sample do\n#{code}\nend\n#{others}")
          Ineffective.infer([id], options(modules))[id]
        end

      assert alone == together
      assert map_size(alone.latent) > 0
    end

    test "fall back to Any" do
      others = """
      defprotocol Any1 do
        @fallback_to_any true
        def go(x)
      end
      defimpl Any1, for: Any do
        def go(_), do: :erlang.display(1)
      end
      """

      assert effects("def run, do: Any1.go(:a)", others) == [:io]
    end
  end

  describe "built-in functions" do
    test "call the functions they are given" do
      assert effects(
               "def run, do: :maps.iterator(%{a: 1}, fn _, _ -> :erlang.display(1) == :ok end)"
             ) ==
               [:io]

      assert effects("def run, do: :maps.iterator(%{a: 1}, :ordered)") == []
    end

    test "include the send operator of Erlang" do
      assert effects("def run(pid), do: :erlang.!(pid, 1)", "", {:run, 1}) == [:message]
    end

    test "exit if a process does not answer" do
      labels = effects("def run, do: :gen_server.call(A, 1)")
      assert [:exit, :message] -- labels == []
      refute :dynamic in labels
      refute :exit in effects("def run, do: :gen_server.cast(A, 1)")
    end

    test "are told apart by arity" do
      refute :state in effects("def run(state), do: :rand.jump(state)", "", {:run, 1})
      assert :state in effects("def run, do: :rand.jump()")
    end
  end

  describe "messages" do
    test "of unknown content do not contain functions" do
      wrapper = "def call(x), do: :gen_server.call(A, x)"
      run = &effects("def run, do: Wrapper.call(#{&1})", "defmodule Wrapper do\n#{wrapper}\nend")

      refute :hook in run.("hd(:ets.lookup(:a, 1))")
      assert :os in run.("{:run, fn -> :os.getpid() end}")
      assert :hook in run.("{:run, fn -> hd(:ets.lookup(:a, 1)).() end}")
    end
  end

  describe "process names" do
    test "may come from anywhere" do
      code = "def run, do: GenServer.whereis(hd(:ets.lookup(:servers, 1)))"
      labels = effects(code)
      assert [:process, :state] -- labels == []
      refute :dynamic in labels
    end

    test "are looked up by a registry of the project" do
      others = """
      defmodule Names do
        def whereis_name(name), do: :erlang.display(name) && self()
      end
      """

      assert :io in effects("def run, do: GenServer.whereis({:via, Names, 1})", others)
      assert :io in effects("def run, do: GenServer.call({:via, Names, 1}, :a)", others)
    end
  end

  describe "exceptions" do
    test "are effects" do
      assert effects("def run, do: raise(\"a\")") == [:raise]
      assert effects("def run, do: throw(1)") == [:throw]
      assert effects("def run, do: exit(1)") == [:exit]
      assert effects("def run, do: Keyword.fetch!([], :a)") == [:raise]
      assert [:fs, :raise] -- effects("def run, do: File.read!(\"a\")") == []
    end

    test "are no effects once caught" do
      assert effects("""
             def run do
               raise "a"
             rescue
               _ -> :ok
             end
             """) == []

      assert effects("def run, do: (try do throw(1) catch x -> x end)") == []
      assert effects("def run, do: (try do exit(1) catch :exit, _ -> 1 end)") == []
      assert effects("def run, do: (try do exit(1) catch _, _ -> 1 end)") == []
    end

    test "of another class or type stay" do
      assert effects("def run, do: (try do exit(1) catch x -> x end)") == [:exit]

      assert effects("def run, do: (try do raise(\"a\") rescue ArgumentError -> 1 end)") == [
               :raise
             ]
    end

    test "of a known type are caught by it" do
      rescued = &effects("def run(x), do: (try do #{&1} rescue #{&2} end)", "", {:run, 1})

      a = ":erlang.error(%RuntimeError{message: \"a\"})"
      b = ":erlang.error(%KeyError{key: x})"

      assert rescued.(a, "e in RuntimeError -> e.message") == []
      assert rescued.(b, "ArgumentError -> 1; KeyError -> 2") == []
      assert rescued.("Enum.each([x], fn _ -> #{a} end)", "RuntimeError -> 1") == []
      assert rescued.("if(x, do: #{a}, else: #{b})", "RuntimeError -> 1") == [:raise]
      assert rescued.("raise(x)", "RuntimeError -> 1") == [:raise]
      assert rescued.(a, "RuntimeError -> #{b}") == [:raise]
    end

    test "raised instead of a caught one have their own type" do
      code = """
      def run(x) do
        try do
          :erlang.error(%KeyError{key: x})
        rescue
          e -> :erlang.raise(:error, if(x, do: e, else: %RuntimeError{}), __STACKTRACE__)
        end
      rescue
        KeyError -> :ok
      end
      """

      assert effects(code, "", {:run, 1}) == [:raise]
    end

    test "raised instead of a caught one may have any type if it is unknown" do
      code = """
      def run(x) do
        try do
          :erlang.error(%KeyError{key: x})
        catch
          :error, e ->
            :erlang.raise(:error, if(x, do: e, else: elem(Process.get(:a), 0)), __STACKTRACE__)
        end
      rescue
        KeyError -> :ok
      end
      """

      assert effects(code, "", {:run, 1}) == [:raise, :state]
      same = String.replace(code, "elem(Process.get(:a), 0)", "e")
      assert effects(same, "", {:run, 1}) == []
    end

    test "of a partly unknown class could be any" do
      code = "def run(x), do: :erlang.raise(if(x == 1, do: :error, else: x), 1, [])"
      assert effects(code, "", {:run, 1}) == [:exit, :raise, :throw]
    end

    test "stay when raised again" do
      assert effects("""
             def run do
               throw(1)
             catch
               kind, reason -> :erlang.raise(kind, reason, __STACKTRACE__)
             end
             """) == [:throw]

      assert effects("""
             def run do
               :erlang.error(%RuntimeError{})
             rescue
               e -> :erlang.raise(:error, e, __STACKTRACE__)
             end
             """) == [:raise]
    end

    test "other effects are kept, including those of handlers and after" do
      assert effects(
               "def run, do: (try do :erlang.display(1); throw(1) catch _ -> :os.getpid() end)"
             ) ==
               [:io, :os]

      assert effects("def run, do: (try do 1 after :erlang.display(1) end)") == [:io]
    end

    test "raised by a callback are caught as well" do
      code = """
      def run, do: safely(fn -> throw(1) end)
      defp safely(f), do: (try do f.() catch _ -> 1 end)
      """

      assert effects(code) == []
      assert effects(String.replace(code, "throw(1)", "exit(1)")) == [:exit]
    end
  end

  describe "processes" do
    test "effects of spawned functions belong to whoever spawns them" do
      assert effects("def run, do: spawn(fn -> :erlang.display(1) end)") == [:io, :process]
      assert effects("def run, do: spawn(:erlang, :display, [1])") == [:io, :process]
      assert :io in effects("def run, do: Task.async(fn -> :erlang.display(1) end)")
      assert :io in effects("def run, do: Task.async(:erlang, :display, [1])")
      assert :fs in effects("def run, do: Agent.start_link(fn -> File.read(\"a\") end)")

      assert :fs in effects(
               "def run(a), do: Agent.get(a, fn _ -> File.read(\"a\") end)",
               "",
               {:run, 1}
             )

      assert :fs in effects(
               "def run, do: [1] |> Task.async_stream(fn _ -> File.read(\"a\") end) |> Enum.to_list()"
             )
    end

    test "functions sent to a server or task count for the sender" do
      for call <- [
            "Agent.cast(:a, fn _ -> File.read(\"a\") end)",
            "Agent.update(:a, fn _ -> File.read(\"a\") end)",
            "GenServer.cast(:a, fn -> File.read(\"a\") end)",
            "GenServer.call(:a, {:run, fn -> File.read(\"a\") end})",
            "Task.start(fn -> File.read(\"a\") end)",
            "Task.start_link(File, :read, [\"a\"])",
            "Task.Supervisor.start_child(:a, fn -> File.read(\"a\") end)",
            "Task.Supervisor.async_nolink(:a, fn -> File.read(\"a\") end)",
            "Task.Supervisor.async_stream(:a, [1], fn _ -> File.read(\"a\") end) |> Enum.to_list()",
            "Process.spawn(fn -> File.read(\"a\") end, [:link])",
            "Node.spawn(:a@b, fn -> File.read(\"a\") end)",
            ":timer.apply_after(1, File, :read, [\"a\"])",
            ":erpc.call(:a@b, fn -> File.read(\"a\") end)"
          ] do
        assert :fs in effects("def run, do: #{call}"), call
      end
    end

    test "exceptions do not leave their process" do
      assert effects("def run, do: spawn(fn -> throw(1) end)") == [:process]
      assert effects("def run, do: spawn_monitor(fn -> exit(1) end)") == [:process]
      assert :throw in effects("def run, do: :erpc.call(:a, fn -> throw(1) end)")
    end

    test "agents have the effects of their functions" do
      refute :random in effects("def run, do: Agent.start_link(fn -> %{} end)")

      assert :random in effects(
               "def run, do: Agent.start_link(fn -> :erlang.unique_integer() end)"
             )

      # A function given by its name could be replaced later on.
      assert :dynamic in effects("def run, do: Agent.start_link(File, :read, [\"a\"])")
    end

    test "starting a server has the effects of its callbacks" do
      server = """
      defmodule Server do
        @behaviour GenServer
        def init(x), do: {:ok, x}
        def handle_call(:read, _from, s), do: {:reply, File.read("a"), s}
        def handle_cast(_, s), do: {:noreply, s}
      end
      """

      labels = effects("def run, do: GenServer.start_link(Server, 1)", server)
      assert [:fs, :message, :process] -- labels == []
      assert labels -- (labels -- [:dynamic, :unavailable, :net, :os, :random]) == []

      quiet = String.replace(server, "File.read(\"a\")", "1")
      refute :fs in effects("def run, do: GenServer.start_link(Server, 1)", quiet)
    end

    test "using a server only sends messages" do
      labels = effects("def run(s), do: GenServer.cast(s, :a)", "", {:run, 1})
      assert :message in labels
      refute :dynamic in labels

      refute :dynamic in effects("def run(s), do: GenServer.call(s, :a)", "", {:run, 1})
    end

    test "functions named in a message count for who sends it, and as :dynamic for who calls them" do
      assert :fs in effects("def run(a), do: Agent.cast(a, File, :read, [])", "", {:run, 1})
      refute :fs in effects("def run(a, f), do: Agent.cast(a, File, f, [])", "", {:run, 2})

      server = "def run, do: (receive do {m, f, a} -> apply(m, f, a) end)"
      assert :dynamic in effects(server)
    end
  end

  describe "supervisors" do
    test "start whatever they are told to" do
      worker = """
      defmodule Worker do
        use GenServer
        def start_link(x), do: GenServer.start_link(__MODULE__, x)
        def init(x), do: {:ok, x}
      end
      """

      code = "def run, do: Supervisor.start_link([Worker], strategy: :one_for_one)"
      labels = effects(code, worker)
      assert [:dynamic, :message, :process] -- labels == []
    end
  end

  describe "types checked by guards" do
    test "limit what a clause gets" do
      code = """
      def run, do: go(%{a: &:erlang.display/1})
      defp go(x) when is_list(x), do: Enum.each(x, & &1.(1))
      defp go(x) when is_map(x), do: 1
      """

      assert effects(code) == []
    end

    test "limit what the following clauses get" do
      code = """
      defp go(x) when is_map(x), do: 1
      defp go(x) when is_tuple(x), do: 1
      defp go(x), do: Enum.each(x, & &1.(1))
      """

      assert effects("def run, do: go({&:erlang.display/1})\n" <> code) == []
      assert effects("def run, do: go([&:erlang.display/1])\n" <> code) == [:io]
    end

    test "limit what the clause passes on" do
      others =
        "defmodule Loud do\ndef go(x) when is_map(x), do: :erlang.display(x)\ndef go(x), do: x\nend"

      for {guard, expected} <- [{"is_list(x)", []}, {"is_map(x)", [:io]}, {"x > 1", [:io]}] do
        code = "def run, do: go(:ets.first(:a))\ndefp go(x) when #{guard}, do: Loud.go(x)"
        assert effects(code, others) -- [:state] == expected, guard

        # Within a nested function.
        code = String.replace(code, "Loud.go(x)", "(fn -> Loud.go(x) end).()")
        assert effects(code, others) -- [:state] == expected, guard
      end
    end

    test "only if nothing else is checked" do
      code = """
      def run, do: go([&:erlang.display/1], 1)
      defp go(x, 0) when is_list(x), do: 1
      defp go(x, _), do: Enum.each(x, & &1.(1))
      """

      assert effects(code) == [:io]

      code = """
      def run(y), do: go([&:erlang.display/1], y)
      defp go(x, y) when is_list(x) and y > 1, do: 1
      defp go(x, _), do: Enum.each(x, & &1.(1))
      """

      assert effects(code, "", {:run, 1}) == [:io]
    end

    test "keep clauses for atoms which are not known" do
      code = """
      def run(x), do: go(x)
      defp go(x) when is_atom(x), do: check(x)
      defp check(x) when x == nil or x == :a, do: :erlang.display(x)
      defp check(x), do: x
      """

      assert effects(code, "", {:run, 1}) == [:io]
    end

    test "streams made of functions are still called" do
      code = """
      def run, do: go(Stream.map([1], &:erlang.display/1))
      defp go(x) when is_list(x), do: 1
      defp go(x), do: Enum.to_list(x)
      """

      assert without_raise(effects(code)) == [:io]
    end
  end

  describe "values which are too deep to keep track of" do
    test "may be what a function returned" do
      for {wrap, unwrap} <- [
            {"%{a: %{b: %{c: %{d: %{e: %{g: f.(1)}}}}}}", "x.a.b.c.d.e.g.()"},
            {"{{{{{{{f.(1)}}}}}}}", "({{{{{{{f}}}}}}} = x; f.())"}
          ] do
        code = """
        def run, do: go(fn x -> fn -> :erlang.display(x) end end)
        defp go(f), do: call(#{wrap})
        defp call(x), do: #{unwrap}
        """

        assert effects(code) == [:io], wrap
      end
    end
  end

  test "nominal types are followed" do
    # `:erl_anno.line/1` returns a `line()`, which is nominal since OTP 28, so not a function.
    code = "def run, do: :erl_anno.line(hd(:ets.tab2list(:a))).()"
    assert without_raise(effects(code)) == [:state]
  end

  describe "generated functions" do
    test "of an unknown module are those of any module that has them" do
      schema = "defmodule Schema do\ndef __unusual__(x), do: :erlang.display(x)\nend"
      code = "def run(m), do: go([m | :ets.tab2list(:a)])\ndefp go([m | _]), do: m.__unusual__(1)"
      assert :io in effects(code, schema, {:run, 1})
      assert effects("def run, do: hd(:ets.tab2list(:a)).__unusual__(1)", schema) == [:io, :state]
    end

    test "of structs all do the same" do
      assert effects("def run, do: hd(:ets.tab2list(:a)).__struct__()") == [:state]

      code = """
      def run, do: hd(:ets.tab2list(:a)).__struct__(Stream.map([a: 1], &:erlang.display/1))
      """

      assert without_raise(effects(code)) == [:io, :state]
      assert :dynamic in effects("def run, do: hd(:ets.tab2list(:a)).__struct__().a.()")
    end
  end

  describe "sorting and folding" do
    test "keep the elements" do
      loud = "(fn -> :erlang.display(1) end)"

      for expression <- [
            "Enum.sort([#{loud}])",
            "Enum.sort(MapSet.new([#{loud}]), :desc)",
            ":lists.reverse([#{loud}])",
            ":maps.fold(fn _, v, a -> [v | a] end, [], %{a: #{loud}})"
          ] do
        code = "def run, do: hd(#{expression}).()"
        assert without_raise(effects(code)) == [:io], expression
      end
    end

    test "call the function they are given" do
      by = "defmodule By do\ndef compare(a, _), do: :erlang.display(a) && :lt\nend"
      run = &without_raise(effects("def run, do: #{&1}", by))

      assert run.("Enum.sort([1, 2], fn a, b -> :erlang.display(a) && a < b end)") == [:io]
      assert run.(":maps.fold(fn _, v, _ -> :erlang.display(v) end, 1, %{a: 1})") == [:io]
      assert run.("Enum.sort([1, 2], By)") == [:io]
      assert run.("Enum.sort([1, 2], {:desc, By})") == [:io]
      assert run.("Enum.sort([1, 2], :desc)") == []
    end
  end

  describe "options" do
    test "effects can be assumed" do
      modules = compile("defmodule Sample do\ndef run, do: Missing.go()\nend")
      id = {Sample, :run, 0}

      for assume <- [[{"Missing", [:net]}], [{"Missing.go/0", [:net]}]] do
        assert %{^id => %{labels: labels}} =
                 Ineffective.infer([id], modules: modules, assume: assume)

        assert Map.keys(labels) == [:net]
      end
    end

    test "modules of other applications are not considered for calls of unknown modules" do
      modules = compile("defmodule Sample do\ndef run, do: :ets.first(:a).raise(1, 2)\nend")
      id = {Sample, :run, 0}

      # Only a module of Mix has such a function.
      for {applications, expected} <- [
            {[:logger], [:dynamic, :state]},
            {[:logger, :mix], [:raise, :state]}
          ] do
        %{^id => effects} =
          Ineffective.infer([id], options(modules, applications: applications))

        assert effects.labels |> Map.keys() |> Enum.sort() == expected
      end
    end

    test "invalid assumptions raise" do
      assert_raise ArgumentError, fn -> Ineffective.infer([], assume: [{"A.*", []}]) end

      assert_raise ArgumentError, ~r/unknown effect/, fn ->
        Ineffective.infer([], assume: [{"A", [:oi]}])
      end
    end
  end
end
