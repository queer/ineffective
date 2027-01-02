defmodule Ineffective.AssumptionsTest do
  use Ineffective.EffectCase

  alias Ineffective.{Assumptions, Beam, Policy}

  @warn "def run, do: IO.warn(\"\")"

  # Otherwise, a typo or a new version of Elixir could make one useless.
  test "are about functions which exist" do
    beam = Beam.new()

    missing =
      for {source, _effects, leaf: true} <- Assumptions.default(),
          source not in [":HashDict", ":HashSet"],
          not known?(beam, Policy.parse_pattern!(source)),
          do: source

    assert missing == []
    refute Beam.exists?(beam, :HashDict)
    refute Beam.exists?(beam, :HashSet)
  end

  defp known?(beam, {:function, id}), do: Beam.function?(beam, id)
  defp known?(beam, {:module, module}), do: Beam.readable?(beam, module)

  test "are described in the documentation" do
    {:docs_v1, _, _, _, %{"en" => documentation}, _, _} = Code.fetch_docs(Assumptions)

    assert Assumptions.default() != []

    for {source, effects, leaf: true} <- Assumptions.default(),
        do: assert(documentation =~ "`#{source}` - `#{inspect(effects)}`")
  end

  test "are used by default" do
    assert infer(@warn) == []
    assert infer("def run, do: File.write!(\"a\", \"b\")") -- [:raise] == [:fs]
    assert infer("def run, do: raise(inspect(self()))") -- [:raise] == [:process]
  end

  test "can be replaced one by one" do
    assert infer(@warn, assume: [{"IO.warn/1", [:io]}]) == [:io]
    assert infer(@warn, assume: [{"IO.warn/2", [:io]}]) == []
    # This is about all functions of the module, including those with a default.
    assert infer(@warn, assume: [{"IO", [:net]}]) == [:net]
  end

  test "can be turned off" do
    code = "def run, do: :file.delete(~c\"a\")"
    assert infer(code) == [:fs]
    refute :fs in infer(code, default_assumptions: false)

    options = [default_assumptions: false, assume: [{":file.delete/1", [:os]}]]
    assert infer(code, options) == [:os]
  end

  test "tell apart what evaluates code from what only prepares it" do
    assert :dynamic in infer("def run, do: :erl_eval.exprs([], [])")
    assert infer("def run, do: :compile.forms([])") == [:dynamic]
    assert infer("def run, do: :compile.file(~c\"a\")") == [:dynamic, :fs]
    assert infer("def run, do: Code.eval_string(\"1\")") == [:dynamic]
    assert infer("def run, do: Code.compile_file(\"a\")") == [:dynamic, :fs]
    assert :dynamic in infer("def run, do: Module.create(A, [], [])")
    assert infer("def run, do: :erl_eval.add_binding(:X, 1, :erl_eval.new_bindings())") == []
  end

  test "do not hide functions which are called later" do
    halt = "fn _ -> :erlang.halt() end"
    assert :os in infer("def run, do: :sys.replace_state(self(), #{halt})")

    lazy = "require Logger\ndef run, do: Logger.error(fn -> :erlang.halt() end)"
    assert [:io, :os] -- infer(lazy) == []
  end

  describe "about functions which are given others" do
    @adapter """
    defmodule Adapter do
      def tx(f), do: f.()
      def tx(f, _options), do: f.()
      def all(m), do: m.first.() && m.second.()
      @spec size(term) :: integer
      def size(_), do: 1
      def handler, do: fn -> :erlang.halt() end
    end
    """

    @assume [{"Adapter", [:net]}]
    @leaf [{"Adapter", [:net], leaf: true}]

    test "these count as called" do
      halt = "fn -> :erlang.halt() end"

      for call <- [
            "tx(#{halt})",
            "tx(&:erlang.halt/0)",
            "tx(#{halt}, [])",
            "all(%{first: fn -> 1 end, second: #{halt}})",
            "tx(fn -> #{halt} end)"
          ] do
        assert infer("def run, do: Adapter.#{call}", [assume: @assume], @adapter) == [:net, :os]
        assert infer("def run, do: Adapter.#{call}", [assume: @leaf], @adapter) == [:net]
      end

      # Also if only the caller knows what is given.
      code = "def run, do: go(#{halt})\ndef go(f), do: Adapter.tx(f)"
      assert infer(code, [assume: @assume], @adapter) == [:net, :os]

      assert infer(
               "def run, do: go(1)\ndef go(f), do: Adapter.tx(f)",
               [assume: @assume],
               @adapter
             ) == [:net]
    end

    test "what is unknown remains so" do
      code = "def run, do: Adapter.tx(fn -> apply(:ets.first(:a), :ets.first(:a), [1]) end)"
      assert infer(code, [assume: @assume], @adapter) == [:dynamic, :net, :state]

      assert infer("def run, do: Adapter.tx(&Missing.go/0)", [assume: @assume], @adapter) == [
               :net,
               :unavailable
             ]
    end

    test "a function that is returned is a hook, unless its type is known" do
      assert infer("def run, do: Adapter.handler().()", [assume: @assume], @adapter) == [
               :hook,
               :net
             ]

      assert infer("def run, do: to_string(Adapter.size(1))", [assume: @assume], @adapter) == [
               :net
             ]
    end

    test "a handler vouches for the process they are called in" do
      others = """
      defmodule Repo do
        use Ineffective
        @effect :in_transaction
        def lock, do: 1
        @handles_in_process :in_transaction
        def transaction(f), do: Adapter.tx(f)
      end
      """

      options = [assume: @assume, effects: [in_transaction: []]]
      direct = [handles_in_process: [in_transaction: ["Adapter.tx/1"]]] ++ options

      for {function, options} <- [{"Repo.transaction", options}, {"Adapter.tx", direct}] do
        run = &infer("def run, do: #{function}(#{&1})", options, @adapter <> others)
        assert run.("&Repo.lock/0") == [:net]
        assert run.("fn -> spawn(&Repo.lock/0) end") == [:in_transaction, :net, :process]
        assert run.("fn -> Adapter.tx(&Repo.lock/0, 1) end") == [:in_transaction, :net]
      end

      code = "def run, do: go(&Repo.lock/0)\ndef go(f), do: Adapter.tx(f)"
      assert infer(code, direct, @adapter <> others) == [:net]
      assert infer(code, options, @adapter <> others) == [:in_transaction, :net]
    end
  end

  test "are about calls, not about the function itself" do
    modules =
      compile("defmodule Sample do\ndef leaf, do: Process.get(:a)\ndef run, do: leaf()\nend")

    options = options(modules, assume: [{"Sample.leaf/0", [:net]}])
    [leaf, run] = ids = [{Sample, :leaf, 0}, {Sample, :run, 0}]
    effects = Ineffective.infer(ids, options)
    assert Map.keys(effects[leaf].labels) == [:state]
    assert Map.keys(effects[run].labels) == [:net]

    rules = [{"Sample", deny: [:state, :net]}]
    violations = Ineffective.check([Sample], rules, options)
    assert [{^leaf, :state}, {^run, :net}] = for(v <- violations, do: {v.function, v.effect})

    assert Ineffective.Report.explain(run, effects[run].labels.net) =~
             "Sample.run/0 calls Sample.leaf/0, which is assumed to have the effect (sample.ex:3)"
  end

  test "raise if they are invalid" do
    for assumption <- [{"IO", [], leaf: 1}, {"IO", [], [:leaf]}, {"IO.*", []}, {"IO", :all}, "IO"] do
      assert_raise ArgumentError, ~r/invalid assumption/, fn ->
        Ineffective.infer([], assume: [assumption])
      end
    end
  end

  defp infer(code, options \\ [], others \\ "") do
    modules = compile("#{others}\ndefmodule Sample do\n#{code}\nend")
    id = {Sample, :run, 0}
    %{^id => effects} = Ineffective.infer([id], options(modules, options))
    effects.labels |> Map.keys() |> Enum.sort()
  end
end
