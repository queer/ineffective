defmodule Ineffective.RuntimeTest do
  @moduledoc """
  Compares inferred effects with what happens when code runs.

  The examples in the documentation of Elixir are run while tracing calls of functions which are
  declared to have effects in `Ineffective.Trusted`. Each of these effects must be inferred.
  """

  # Tracing affects the whole VM.
  use ExUnit.Case, async: false

  alias Ineffective.Trusted

  @modules [
    Access,
    Agent,
    Base,
    Bitwise,
    Date,
    Date.Range,
    DateTime,
    Enum,
    Exception,
    File,
    Float,
    Function,
    Integer,
    Kernel,
    Keyword,
    List,
    Map,
    MapSet,
    NaiveDateTime,
    OptionParser,
    Path,
    Process,
    Range,
    Regex,
    Stream,
    String,
    StringIO,
    Task,
    Time,
    Tuple,
    URI,
    Version
  ]

  # Examples stopping the VM or waiting for something.
  @skipped ~r/halt|exit\(|receive/

  @assumed [
    # Error messages are assumed to be pure, but inspecting atoms and structs reads configuration.
    {:state, {:persistent_term, :get, 2}, {:elixir_config, :identifier_tokenizer, 0}},
    # `URI.default_port/1` is declared to be pure.
    {:state, {:ets, :lookup, 2}, {:elixir_config, :get, 2}}
  ]

  setup do
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug_info) end)
  end

  @tag timeout: 300_000, capture_log: true
  test "effects at run time are inferred" do
    compiled = @modules |> Enum.flat_map(&examples/1) |> Enum.with_index() |> Enum.map(&compile/1)
    modules = Enum.flat_map(compiled, &elem(&1, 0))
    # An example may define modules besides the one it is run in.
    examples = for {[_ | _], module, source} <- compiled, do: {module, source}
    assert length(examples) > 1000

    inferred =
      Ineffective.infer(for({module, _} <- examples, do: {module, :run, 0}), modules: modules)

    traced = trace_effects()

    missed =
      for {module, source} <- examples,
          labels = inferred[{module, :run, 0}].labels,
          not is_map_key(labels, :dynamic),
          {function, caller} <- run(module),
          # What a declared function does internally is part of its declaration.
          caller == nil or Trusted.get(caller) == nil,
          label <- traced[function] -- encapsulated(caller),
          not is_map_key(labels, label),
          {label, function, caller} not in @assumed,
          do: {label, function, caller, source}

    assert missed == []
  end

  defp encapsulated({module, name, _arity}), do: Trusted.encapsulated(module, name)
  defp encapsulated(nil), do: []

  defp examples(module) do
    {:docs_v1, _, _, _, moduledoc, _, docs} = Code.fetch_docs(module)

    for %{"en" => text} <- [moduledoc | Enum.map(docs, &elem(&1, 3))],
        paragraph <- String.split(text, ~r/\n\s*\n/),
        lines = Regex.scan(~r/^\s*(?:iex|\.\.\.)> ?(.*)$/m, paragraph, capture: :all_but_first),
        lines != [],
        source = Enum.join(lines, "\n"),
        not (source =~ @skipped),
        do: source
  end

  # Some examples are not meant to compile, or refer to modules that are defined elsewhere.
  defp compile({source, index}) do
    module = Module.concat(__MODULE__, "Example#{index}")

    code = """
    defmodule #{inspect(module)} do
      import Bitwise, warn: false
      require Integer

      def run do
        #{source}
      end
    end
    """

    {modules, _diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          Code.compile_string(code)
        rescue
          _ -> []
        end
      end)

    {modules, module, source}
  end

  # Returns the traced functions and their effects.
  defp trace_effects do
    traced =
      for {module, _file} <- :code.all_loaded(),
          {name, arity} <- module.module_info(:exports),
          function = {module, name, arity},
          %{labels: [_ | _] = labels} <- [Trusted.get(function)],
          into: %{},
          do: {function, labels}

    with_caller = [{:_, [], [{:message, {:caller}}]}]
    for {function, _labels} <- traced, do: :erlang.trace_pattern(function, with_caller, [])
    on_exit(fn -> :erlang.trace_pattern({:_, :_, :_}, false, []) end)
    traced
  end

  # Returns the traced functions that were called, and their callers.
  defp run(module) do
    # Not traced, so that all modules are loaded.
    start(module, [])
    start(module, [:call])

    for {function, caller} <- Enum.uniq(calls()),
        not match?({:error_handler, _, _}, caller),
        do: {function, if(caller != :undefined, do: caller)}
  end

  defp start(module, trace_flags) do
    {:ok, device} = StringIO.open("")

    {pid, reference} =
      spawn_monitor(fn ->
        receive do: (:go -> :ok)

        try do
          module.run()
        catch
          _, _ -> :ok
        end
      end)

    Process.group_leader(pid, device)
    if trace_flags != [], do: :erlang.trace(pid, true, trace_flags)
    send(pid, :go)
    assert_receive {:DOWN, ^reference, _, _, _}, 5000

    # All trace messages of the process have arrived once this has.
    delivered = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^delivered}
  end

  defp calls do
    receive do
      {:trace, _pid, :call, {module, name, args}, caller} ->
        [{{module, name, length(args)}, caller} | calls()]
    after
      0 -> []
    end
  end
end
