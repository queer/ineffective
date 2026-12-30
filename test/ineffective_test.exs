defmodule IneffectiveTest do
  use Ineffective.EffectCase, async: false

  describe "direct and transitive effects" do
    test "pure code has none" do
      assert effects("def run, do: Enum.map([1, 2], &(&1 + 1)) |> Enum.sum()") == []
    end

    test "built-in effects are found" do
      assert effects("def run, do: IO.puts(\"a\")") == [:io]
      assert effects("def run, do: File.read(\"a\")") == [:fs]
      assert effects("def run, do: System.get_env(\"A\")") == [:os]
      assert effects("def run, do: System.monotonic_time()") == [:time]
      assert effects("def run, do: Enum.random([1, 2])") == [:random]
      assert effects("def run, do: Process.put(:a, 1)") == [:state]
      assert effects("def run, do: :ets.lookup(:a, 1)") == [:state]
      assert effects("def run, do: send(self(), 1)") == [:message, :process]
      assert effects("def run, do: :gen_tcp.connect(~c\"a\", 1, [])") == [:net]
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
               "defmodule Other do\ndef b, do: IO.puts(\"b\")\nend"
             ) == [:io]
    end

    test "are found through mutual recursion" do
      assert effects("""
             def run, do: even(10)
             defp even(0), do: true
             defp even(n), do: odd(n - 1)
             defp odd(0), do: IO.puts("odd")
             defp odd(n), do: even(n - 1)
             """) == [:io]
    end

    test "are found in guards of macros, comprehensions, with and default arguments" do
      assert effects("def run, do: for(x <- [1], do: IO.puts(x))") == [:io]
      assert effects("def run, do: with(:ok <- IO.puts(1), do: :ok)") == [:io]
      assert effects("def run(x \\\\ System.pid()), do: x") == [:os]
      assert effects("def run, do: \"a\#{IO.puts(1)}\"") == [:io]
    end

    test "code that is not called does not count" do
      assert effects("def run, do: 1\ndef other, do: IO.puts(1)") == []
      assert effects("def run, do: fn -> IO.puts(1) end") == []
      assert effects("def run, do: &IO.puts/1") == []
    end
  end

  describe "higher-order functions" do
    test "have the effects of the functions they are given" do
      assert effects("def run, do: Enum.each([1], &IO.puts/1)") == [:io]
      assert effects("def run, do: Enum.reduce([1], 0, fn x, a -> IO.puts(x); a end)") == [:io]
      assert effects("def run, do: :lists.foreach(fn x -> IO.puts(x) end, [1])") == [:io]
    end

    test "are polymorphic: callers do not affect each other" do
      code = """
      def run, do: twice(fn x -> x + 1 end)
      def loud, do: twice(fn x -> IO.puts(x); x end)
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

    test "functions are followed through data structures" do
      assert effects("def run, do: %{f: fn -> IO.puts(1) end}.f.()") == [:io]
      assert effects("def run, do: hd([fn -> IO.puts(1) end]).()") == [:io]
      assert effects("def run, do: elem({1, fn -> IO.puts(1) end}, 1).()") == [:io]
      assert effects("def run, do: Keyword.get([f: fn -> IO.puts(1) end], :f).()") == [:io]

      assert effects("def run, do: Map.fetch!(Map.new([{:f, fn -> IO.puts(1) end}]), :f).()") ==
               [:io]
    end

    test "only the selected function counts if the structure is known" do
      code = "def run, do: %{quiet: fn -> 1 end, loud: fn -> IO.puts(1) end}.quiet.()"
      assert effects(code) == []
    end

    test "functions returned by functions and captured in others" do
      assert effects("""
             def run, do: compose(fn x -> x end, &IO.puts/1).(1)
             defp compose(f, g), do: fn x -> g.(f.(x)) end
             """) == [:io]
    end

    test "accumulated closures" do
      assert effects("""
             def run, do: Enum.reduce([1, 2], fn x -> x end, &wrap/2).(1)
             defp wrap(n, f), do: fn x -> IO.puts(n); f.(x) end
             """) == [:io]
    end

    test "church-encoded recursion terminates" do
      assert effects("""
             def run, do: fix(fn self, n -> if n == 0, do: IO.puts(0), else: self.(self, n - 1) end)
             defp fix(f), do: f.(f, 3)
             """) == [:io]
    end

    test "lazy streams have an effect once they are used" do
      assert effects("def run, do: Stream.map([1], &IO.puts/1)") == []
      assert effects("def run, do: [1] |> Stream.map(&IO.puts/1) |> Enum.to_list()") == [:io]
      assert effects("def run, do: [1] |> Stream.map(&IO.puts/1) |> Stream.run()") == [:io]
    end
  end

  describe "the standard library" do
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
            "Function.capture(IO, :puts, 1).(1)",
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
            "Exception.message(1) |> then(F)"
          ] do
        call =
          call
          |> String.replace("F0", "fn -> IO.puts(1) end")
          |> String.replace("F2", "fn _, _ -> IO.puts(1) end")
          |> String.replace("F3", "fn _, _, _ -> IO.puts(1) end")
          |> String.replace("F)", "fn _ -> IO.puts(1) end)")
          |> String.replace("F,", "fn _ -> IO.puts(1) end,")

        if String.contains?(call, "sort([1, 2]") do
          assert effects("def run, do: Enum.sort([1, 2], fn _, _ -> IO.puts(1) end)") == [:io]
        else
          assert :io in effects("def run, do: #{call}"), call
        end
      end
    end

    test "is pure where it should be" do
      for call <- [
            "Enum.zip([1], [2])",
            "Enum.sort_by([1], & &1, :desc)",
            "Enum.max([~D[2020-01-01]], Date)",
            "String.split(\"a b\") |> Enum.map(&String.capitalize/1) |> Enum.join(\", \")",
            "String.at(\"abc\", 1) |> String.pad_leading(3)",
            "Regex.run(~r/a/, \"a\")",
            "Regex.named_captures(~r/(?<a>.)/, \"a\")",
            "inspect(%{a: [1]})",
            "%{a: %{b: 1}} |> put_in([:a, :b], 2) |> get_in([:a, :b])",
            "Date.add(~D[2020-01-01], 1) |> Date.to_iso8601()",
            "Calendar.ISO.valid_date?(2020, 1, 1)",
            "Version.match?(\"1.0.0\", \"~> 1.0\")",
            "URI.parse(\"http://a.b\") |> URI.to_string()",
            "Path.join([\"a\", \"b\"]) |> Path.extname()",
            "JSON.encode_to_iodata!(%{a: 1}) |> IO.iodata_to_binary() |> JSON.decode()",
            "Base.encode64(:crypto.hash(:sha256, \"a\"))",
            "Integer.parse(\"1\") |> elem(0) |> Integer.to_string()",
            "Stream.cycle([1]) |> Stream.map(& &1) |> Enum.take(1)",
            "MapSet.union(MapSet.new([1]), MapSet.new([2])) |> Enum.count()",
            "Float.round(1.0, 2) |> to_string()",
            ":queue.in(1, :queue.new()) |> :queue.len()",
            "for(<<c <- \"abc\">>, into: \"\", do: <<c + 1>>)"
          ] do
        labels = effects("def run, do: #{call}")
        assert labels -- [:raise] == [], "#{call} has #{inspect(labels)}"
      end
    end
  end

  describe "language features" do
    test "are covered" do
      loud = "defmodule Loud do\ndef go(x \\\\ 1), do: IO.puts(x)\nend\n"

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
      assert effects(code <> "defp call(f), do: f.(%{a: &IO.puts/1})") == [:io]

      size = "fn <<x::binary-size(n), _::binary>> -> IO.puts(x) && n end"
      assert effects("def run, do: go(1)\ndefp go(n), do: Enum.each([\"ab\"], #{size})") == [:io]
    end

    test "custom implementations of Enumerable, Collectable and Access" do
      others = """
      defmodule Loud do
        defstruct []
        @behaviour Access
        def fetch(_, _), do: (IO.puts(1); :error)
        def get_and_update(d, _, _), do: {1, d}
        def pop(d, _), do: {1, d}
      end
      defimpl Enumerable, for: Loud do
        def count(_), do: {:error, __MODULE__}
        def member?(_, _), do: {:error, __MODULE__}
        def slice(_), do: {:error, __MODULE__}
        def reduce(_, {_, acc}, _), do: (System.pid(); {:done, acc})
      end
      defimpl Collectable, for: Loud do
        def into(x), do: {x, fn acc, _ -> (File.cwd(); acc) end}
      end
      """

      assert effects("def run, do: struct(Loud)[:a]", others) == [:io]
      assert effects("def run, do: Enum.to_list(struct(Loud))", others) == [:os]
      assert effects("def run, do: Enum.into([1], struct(Loud))", others) == [:fs]
      assert effects("def run(x), do: Enum.count(x)", others, {:run, 1}) == []
    end

    test "data of unknown origin is assumed to be a plain collection" do
      others = """
      defmodule Loud do
        defstruct []
      end
      defimpl Enumerable, for: Loud do
        def count(_), do: {:ok, IO.puts(1)}
        def member?(_, _), do: {:error, __MODULE__}
        def slice(_), do: {:error, __MODULE__}
        def reduce(_, {_, acc}, _), do: {:done, acc}
      end
      """

      assert effects("def run, do: Enum.count(Process.get(:a))", others) == [:state]

      # Known structs are not forgotten, even if they are too deeply nested to be tracked.
      nested = String.duplicate("[", 12) <> "struct(Loud)" <> String.duplicate("]", 12)

      code =
        "def run, do: count(#{nested})\ndefp count([x]), do: count(x)\ndefp count(x), do: Enum.count(x)"

      assert effects(code, others) == [:io]
    end
  end

  describe "dynamic dispatch" do
    @loud "defmodule Loud do\ndef go(x), do: IO.puts(x)\nend"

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
      assert effects("def run, do: apply(&IO.puts/1, [1])") == [:io]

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
        "defmodule Other do\ndef a(_), do: self()\ndef b(_), do: IO.puts(1)\ndef c, do: exit(1)\nend"

      code = "def run(name), do: apply(Other, String.to_existing_atom(name), [1])"
      assert effects(code, other, {:run, 1}) == [:io, :process]
    end

    test "to an unknown target is :dynamic" do
      assert :dynamic in effects("def run, do: Application.get_env(:a, :b).go(1)")
      assert :dynamic in effects("def run, do: hd(:ets.lookup(:a, 1)).()")
      assert :dynamic in effects("def run, do: String.to_atom(IO.gets(\"\")).go(1)")

      assert :dynamic in effects("def run, do: apply(Enum, :ets.first(:a), [1])")
      assert :dynamic in effects("def run, do: (receive do f -> f.() end)")
    end

    test "to a function captured by name" do
      assert :dynamic in effects("def run, do: (m = :ets.first(:a); (&m.go/1).(1))")
    end

    test "tells tagged tuples apart" do
      code = """
      def run(x) do
        case go(x) do
          {:ok, fun} -> fun
          {:error, fun} -> fun.()
        end
      end

      defp go(1), do: {:ok, fn -> IO.puts(1) end}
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

    test "to a missing module is :dynamic" do
      assert effects("def run, do: Missing.go()") == [:dynamic]
      assert effects("def run, do: :missing.go()") == [:dynamic]
      assert effects("def run, do: go(Missing)\ndefp go(m), do: m.go()") == [:dynamic]
    end

    test "to an atom that is data fails" do
      assert effects("def run, do: go(:name)\ndefp go(m), do: m.go()") == []
    end

    test "with $handle_undefined_function is :dynamic" do
      magic = "defmodule Magic do\ndef unquote(:\"$handle_undefined_function\")(_, _), do: 1\nend"
      assert effects("def run, do: Magic.anything()", magic) == [:dynamic]
    end

    test "evaluating code is :dynamic" do
      assert effects("def run, do: Code.eval_string(\"1\")") == [:code, :dynamic]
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
      def speak(dog), do: IO.puts(dog.name)
    end
    defimpl Speak, for: Fish do
      def speak(_), do: :blub
    end
    defimpl Speak, for: Integer do
      def speak(_), do: System.pid()
    end
    """

    test "use the implementation of a known type" do
      assert effects("def run, do: Speak.speak(struct(Dog))", @protocol) == [:io]
      assert effects("def run, do: Speak.speak(struct(Fish))", @protocol) == []
      assert effects("def run, do: Speak.speak(1)", @protocol) == [:os]
      assert effects("def run, do: go(1)\ndefp go(x), do: Speak.speak(x)", @protocol) == [:os]
    end

    test "consider all implementations for an unknown type" do
      assert effects("def run, do: Speak.speak(Process.get(:a))", @protocol) == [:io, :os, :state]
    end

    test "see implementations for structs in updated and joined values" do
      code = """
      def run(x), do: Speak.speak(if(x, do: Map.put(struct(Dog), :name, 1), else: %{}))
      """

      assert effects(code, @protocol, {:run, 1}) == [:io]
    end

    test "of the standard library use implementations of the project" do
      others = """
      defmodule Temperature do
        defstruct [:degrees]
        defimpl String.Chars do
          def to_string(t), do: (IO.puts("!"); "\#{t.degrees}")
        end
      end
      """

      assert effects("def run, do: \"\#{struct(Temperature)}\"", others) == [:io]
    end

    test "fall back to Any" do
      others = """
      defprotocol Any1 do
        @fallback_to_any true
        def go(x)
      end
      defimpl Any1, for: Any do
        def go(_), do: IO.puts(1)
      end
      """

      assert effects("def run, do: Any1.go(:a)", others) == [:io]
    end
  end

  describe "built-in functions" do
    test "call the functions they are given" do
      assert effects("def run, do: :maps.iterator(%{a: 1}, fn _, _ -> IO.puts(1) == :ok end)") ==
               [:io]

      assert effects("def run, do: :maps.iterator(%{a: 1}, :ordered)") == []

      code =
        "def run(s), do: Code.string_to_quoted(s, static_atoms_encoder: fn _, _ -> IO.puts(1) end)"

      assert effects(code, "", {:run, 1}) == [:io]
    end

    test "include the send operator of Erlang" do
      assert effects("def run(pid), do: :erlang.!(pid, 1)", "", {:run, 1}) == [:message]
    end

    test "exit if a process does not answer" do
      assert effects("def run, do: :gen_server.call(A, 1)") == [:exit, :message]
      assert effects("def run, do: :gen_server.cast(A, 1)") == [:message]
    end

    test "are told apart by arity" do
      assert effects("def run(state), do: :rand.jump(state)", "", {:run, 1}) == []
      assert effects("def run, do: :rand.jump()") == [:random]
    end
  end

  describe "messages" do
    test "of unknown content do not contain functions" do
      wrapper = "def call(x), do: :gen_server.call(A, x)"
      run = &effects("def run, do: Wrapper.call(#{&1})", "defmodule Wrapper do\n#{wrapper}\nend")

      assert run.("hd(:ets.lookup(:a, 1))") == [:exit, :message, :state]
      assert run.("{:run, fn -> IO.puts(1) end}") == [:exit, :io, :message]

      assert run.("{:run, fn -> hd(:ets.lookup(:a, 1)).() end}") == [
               :dynamic,
               :exit,
               :message,
               :state
             ]
    end
  end

  describe "process names" do
    test "may come from anywhere" do
      code = "def run, do: GenServer.whereis(hd(:ets.lookup(:servers, 1)))"
      assert effects(code) == [:process, :state]
    end

    test "are looked up by a registry of the project" do
      others = """
      defmodule Names do
        def whereis_name(name), do: IO.inspect(name) && self()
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
      assert effects("def run, do: File.read!(\"a\")") == [:fs, :raise]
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

      assert rescued.("raise(\"a\")", "e in RuntimeError -> e.message") == []
      assert rescued.("raise(KeyError, key: x)", "ArgumentError -> 1; KeyError -> 2") == []
      assert rescued.("Enum.each(x, fn _ -> raise(\"a\") end)", "RuntimeError -> 1") == []

      assert rescued.("if(x, do: raise(\"a\"), else: raise(ArgumentError))", "RuntimeError -> 1") ==
               [:raise]

      assert rescued.("raise(x)", "RuntimeError -> 1") == [:raise]
      assert rescued.("raise(\"a\")", "RuntimeError -> raise(\"b\")") == [:raise]
    end

    test "raised instead of a caught one have their own type" do
      code = """
      def run(x) do
        try do
          raise KeyError, key: x
        rescue
          e -> :erlang.raise(:error, if(x, do: e, else: %RuntimeError{}), __STACKTRACE__)
        end
      rescue
        KeyError -> :ok
      end
      """

      assert effects(code, "", {:run, 1}) == [:raise]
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
               raise "a"
             rescue
               e -> reraise e, __STACKTRACE__
             end
             """) == [:raise]
    end

    test "other effects are kept, including those of handlers and after" do
      assert effects("def run, do: (try do IO.puts(1); throw(1) catch _ -> System.pid() end)") ==
               [:io, :os]

      assert effects("def run, do: (try do 1 after IO.puts(1) end)") == [:io]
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
      assert effects("def run, do: spawn(fn -> IO.puts(1) end)") == [:io, :process]
      assert effects("def run, do: spawn(IO, :puts, [1])") == [:io, :process]
      assert :io in effects("def run, do: Task.async(fn -> IO.puts(1) end)")
      assert :io in effects("def run, do: Task.async(IO, :puts, [1])")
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
            "Agent.cast(:a, File, :read, [])",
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
      assert effects("def run, do: spawn(fn -> raise(\"a\") end)") == [:process]
      assert effects("def run, do: Task.async(fn -> raise(\"a\") end)") == [:message, :process]

      assert effects("def run, do: :erpc.call(:a, fn -> raise(\"a\") end)") == [
               :exit,
               :net,
               :process,
               :raise
             ]
    end

    test "agents have the effects of their functions" do
      assert effects("def run, do: Agent.start_link(fn -> %{} end)") == [:message, :process]

      assert effects("def run, do: Agent.start_link(File, :read, [\"a\"])") == [
               :fs,
               :message,
               :process
             ]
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

      assert effects("def run, do: GenServer.start_link(Server, 1)", server) == [
               :fs,
               :message,
               :process
             ]
    end

    test "using a server only sends messages" do
      assert effects("def run(s), do: GenServer.cast(s, :a)", "", {:run, 1})
             |> Enum.member?(:message)

      refute :dynamic in effects("def run(s), do: GenServer.call(s, :a)", "", {:run, 1})
    end
  end

  describe "telemetry" do
    test "is an effect of its own, as handlers are not known" do
      # Only the name matters, the library is not needed.
      telemetry = "defmodule :telemetry do\ndef execute(_, _, _), do: :ok\nend"
      assert effects("def run, do: :telemetry.execute([:a], %{}, %{})", telemetry) == [:telemetry]
    end
  end

  describe "supervisors" do
    @worker """
    defmodule Worker do
      use GenServer
      def start_link(x), do: GenServer.start_link(__MODULE__, x)
      def init(x), do: {:ok, IO.puts(x)}
    end
    """

    @started [:exit, :io, :message, :process]

    test "have the effects of starting their children" do
      for children <- [
            "[Worker]",
            "[{Worker, 1}]",
            "[%{id: 1, start: {Worker, :start_link, [1]}}]",
            "[Supervisor.child_spec({Worker, 1}, id: 2)]"
          ] do
        code = "def run, do: Supervisor.start_link(#{children}, strategy: :one_for_one)"
        assert effects(code, @worker) == @started, children
      end
    end

    test "defined as a module" do
      supervisor = """
      defmodule Sup do
        use Supervisor
        def init(_), do: Supervisor.init([Worker], strategy: :one_for_one)
      end
      """

      assert effects("def run, do: Supervisor.start_link(Sup, 1)", @worker <> supervisor) ==
               @started
    end

    test "started later on" do
      assert effects("def run(s), do: Supervisor.start_child(s, Worker)", @worker, {:run, 1}) ==
               @started

      code = "def run(s), do: DynamicSupervisor.start_child(s, Worker)"
      assert effects(code, @worker, {:run, 1}) == @started

      for module <- ["Supervisor", ":supervisor"] do
        code = "def run(s), do: #{module}.start_child(s, [1])"
        assert :dynamic in effects(code, "", {:run, 1}), module
      end
    end

    test "of unknown children are dynamic" do
      code = "def run, do: Supervisor.start_link(Process.get(:a), strategy: :one_for_one)"
      assert :dynamic in effects(code)
    end

    test "options replace parts of a child specification" do
      code = "def run, do: Supervisor.child_spec({Worker, 1}, "
      assert effects(code <> "id: 2)", @worker) == []
      assert effects(code <> "other: 2)", @worker) == [:raise]
    end
  end

  describe "types checked by guards" do
    test "limit what a clause gets" do
      code = """
      def run, do: go(%{a: &IO.puts/1})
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

      assert effects("def run, do: go({&IO.puts/1})\n" <> code) == []
      assert effects("def run, do: go([&IO.puts/1])\n" <> code) == [:io]
    end

    test "only if nothing else is checked" do
      code = """
      def run, do: go([&IO.puts/1], 1)
      defp go(x, 0) when is_list(x), do: 1
      defp go(x, _), do: Enum.each(x, & &1.(1))
      """

      assert effects(code) == [:io]

      code = """
      def run(y), do: go([&IO.puts/1], y)
      defp go(x, y) when is_list(x) and y > 1, do: 1
      defp go(x, _), do: Enum.each(x, & &1.(1))
      """

      assert effects(code, "", {:run, 1}) == [:io]
    end

    test "streams made of functions are still called" do
      code = """
      def run, do: go(Stream.map([1], &IO.puts/1))
      defp go(x) when is_list(x), do: 1
      defp go(x), do: Enum.to_list(x)
      """

      assert effects(code) == [:io]
    end
  end

  describe "values which are too deep to keep track of" do
    test "may be what a function returned" do
      for {wrap, unwrap} <- [
            {"%{a: %{b: %{c: %{d: %{e: %{g: f.(1)}}}}}}", "x.a.b.c.d.e.g.()"},
            {"{{{{{{{f.(1)}}}}}}}", "({{{{{{{f}}}}}}} = x; f.())"}
          ] do
        code = """
        def run, do: go(fn x -> fn -> IO.puts(x) end end)
        defp go(f), do: call(#{wrap})
        defp call(x), do: #{unwrap}
        """

        assert effects(code) == [:io], wrap
      end
    end
  end

  describe "generated functions" do
    test "of an unknown module are those of any module that has them" do
      schema = "defmodule Schema do\ndef __unusual__(x), do: IO.puts(x)\nend"
      code = "def run(m), do: go([m | :ets.tab2list(:a)])\ndefp go([m | _]), do: m.__unusual__(1)"
      assert :io in effects(code, schema, {:run, 1})
      assert effects("def run, do: hd(:ets.tab2list(:a)).__unusual__(1)", schema) == [:io, :state]
    end

    test "of structs all do the same" do
      assert effects("def run, do: hd(:ets.tab2list(:a)).__struct__()") == [:state]

      code = """
      def run, do: hd(:ets.tab2list(:a)).__struct__(Stream.map([a: 1], &IO.inspect/1))
      """

      assert effects(code) == [:io, :state]
      assert :dynamic in effects("def run, do: hd(:ets.tab2list(:a)).__struct__().a.()")
    end
  end

  describe "sorting and folding" do
    test "keep the elements" do
      loud = "(fn -> IO.puts(1) end)"

      for expression <- [
            "Enum.sort([#{loud}])",
            "Enum.sort(MapSet.new([#{loud}]), :desc)",
            ":lists.reverse([#{loud}])",
            ":maps.fold(fn _, v, a -> [v | a] end, [], %{a: #{loud}})"
          ] do
        assert effects("def run, do: hd(#{expression}).()") == [:io], expression
      end
    end

    test "call the function they are given" do
      assert effects("def run, do: Enum.sort([1, 2], fn a, b -> IO.puts(a) && a < b end)") == [
               :io
             ]

      assert effects("def run, do: :maps.fold(fn _, v, _ -> IO.puts(v) end, 1, %{a: 1})") == [:io]

      by = "defmodule By do\ndef compare(a, _), do: IO.puts(a) && :lt\nend"
      assert effects("def run, do: Enum.sort([1, 2], By)", by) == [:io]
      assert effects("def run, do: Enum.sort([1, 2], {:desc, By})", by) == [:io]
      assert effects("def run, do: Enum.sort([1, 2], :desc)") == []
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

    test "invalid assumptions raise" do
      assert_raise ArgumentError, fn -> Ineffective.infer([], assume: [{"A.*", []}]) end

      assert_raise ArgumentError, ~r/unknown effect/, fn ->
        Ineffective.infer([], assume: [{"A", [:oi]}])
      end
    end
  end
end
