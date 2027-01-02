defmodule Ineffective.Beam do
  @moduledoc """
  Gives access to compiled modules in the code path, without loading them.

  Modules are read once and kept in an ETS table owned by the calling process. They are stored in
  small pieces, as every lookup copies what it returns.
  """

  alias Ineffective.Core
  alias Ineffective.Beam.Reader

  # `loaded` are the directories of modules which may be used when the code runs.
  @enforce_keys [:table, :index]
  defstruct [:table, :index, :reader, loaded: :all]

  @type t :: %__MODULE__{
          table: :ets.table(),
          index: %{module => charlist | binary},
          reader: pid | nil,
          loaded: MapSet.t(charlist) | :all
        }

  # How many modules are read by a task.
  @read_at_once 20

  # If no more modules than this are needed, reading ahead takes longer than it saves.
  @few 20

  # The types a protocol can be implemented for which are not structs.
  @built_in_types [
    Any,
    Atom,
    BitString,
    Float,
    Function,
    Integer,
    List,
    Map,
    PID,
    Port,
    Reference,
    Tuple
  ]

  # Functions of a protocol that do not dispatch on their first argument.
  @protocol_meta [
    :__protocol__,
    :__info__,
    :__deriving__,
    :behaviour_info,
    :impl_for,
    :impl_for!,
    :module_info
  ]

  @doc """
  Indexes all modules in the code path.

  `modules` are additional modules given as `{name, binary}`, which take precedence.
  """
  @spec new([{module, binary}]) :: t
  def new(modules \\ []) do
    files =
      for path <- Enum.reverse(paths()),
          {:ok, files} <- [:file.list_dir(path)],
          file <- files,
          :filename.extension(file) == ~c".beam" do
        {file |> :filename.rootname() |> List.to_atom(), :filename.join(path, file)}
      end

    %__MODULE__{
      # Several processes read modules, see `read_all/2` and `read_ahead/1`.
      table: :ets.new(__MODULE__, [:public]),
      index: Map.merge(Map.new(files), Map.new(modules))
    }
  end

  @doc """
  Limits the result of `exporters/2` to the given applications, and all they depend on at runtime.

  The code path also has modules which are only used while compiling, such as those of Mix.
  Applications without an `.app` file are left out. Those of `modules` are always included, as their
  application may not have one yet.
  """
  @spec limit_to(t, [atom], [module]) :: t
  def limit_to(beam, applications, modules) do
    directories =
      for path <- paths(), {:ok, files} <- [:file.list_dir(path)], file <- files, into: %{} do
        {List.to_string(file), path}
      end

    applications = dependencies([:kernel, :stdlib, :elixir | applications], directories, %{})

    own =
      for module <- modules, file when is_list(file) <- [beam.index[module]], do: directory(file)

    %{beam | loaded: MapSet.new(own ++ Map.values(applications))}
  end

  defp dependencies([], _directories, found), do: found

  defp dependencies([application | rest], directories, found) do
    file = "#{application}.app"

    with false <- is_map_key(found, application),
         %{^file => path} <- directories,
         {:ok, [{:application, _, properties}]} <- :file.consult(:filename.join(path, file)) do
      next = Keyword.take(properties, [:applications, :included_applications])

      dependencies(
        Enum.concat([rest | Keyword.values(next)]),
        directories,
        Map.put(found, application, path)
      )
    else
      _ -> dependencies(rest, directories, found)
    end
  end

  # Modules given as a binary are part of what is checked.
  defp loaded?(%{loaded: :all}, _file), do: true
  defp loaded?(_beam, file) when is_binary(file), do: true
  defp loaded?(%{loaded: directories}, file), do: directory(file) in directories

  defp directory(file), do: :filename.dirname(file)

  @doc """
  Starts to read modules in other processes before they are needed, see `Ineffective.Beam.Reader`.

  What was read is only used once something is asked about a module, so results stay the same.
  """
  @spec read_ahead(t, non_neg_integer) :: t
  def read_ahead(beam, few \\ @few) do
    # The more of them there are, the slower everything else gets.
    case div(System.schedulers_online(), 2) do
      0 ->
        beam

      count ->
        field_access(beam)
        {:ok, reader} = Reader.start_link(&read(beam, &1), count, few)
        %{beam | reader: reader}
    end
  end

  @doc "Frees all memory, and stops to read."
  def delete(beam) do
    if beam.reader, do: Reader.stop(beam.reader)
    :ets.delete(beam.table)
  end

  @doc """
  The directories with all modules.

  Consolidated protocols are left out. They are copies, which Mix may write anew at any time.
  """
  @spec paths() :: [charlist]
  def paths do
    # `erlang`, `prim_file` and others are part of the emulator and not in the code path.
    preloaded = :filename.join(:code.lib_dir(:erts), ~c"ebin")
    Enum.reject(:code.get_path(), &(:filename.basename(&1) == ~c"consolidated")) ++ [preloaded]
  end

  @doc "Whether a module exists."
  def exists?(beam, module) do
    exists? = is_map_key(beam.index, module)
    if not exists?, do: :ets.insert(beam.table, {{:missing, module}})
    exists?
  end

  @doc "Modules and functions that were looked up, but do not exist."
  @spec missing(t) :: [module | mfa]
  def missing(beam), do: for([name] <- :ets.match(beam.table, {{:missing, :"$1"}}), do: name)

  @doc "Adds to the names returned by `missing/1`."
  def add_missing(beam, missing),
    do: :ets.insert(beam.table, for(name <- missing, do: {{:missing, name}}))

  @doc "Whether a module exists and has debug info."
  def readable?(beam, module) do
    memoize(beam, {:readable, module}, fn -> exists?(beam, module) and needed(beam, module) end)
  end

  defp needed(beam, module) do
    {readable?, missing} =
      if beam.reader,
        do: Reader.fetch(beam.reader, module, &read(beam, &1)),
        else: beam |> read(module) |> elem(0)

    add_missing(beam, missing)
    readable?
  end

  @doc "Reads many modules at once. Others are read when something is asked about them."
  @spec read_all(t, [module]) :: :ok
  def read_all(beam, modules) do
    # All of them need this.
    field_access(beam)

    # Every task copies the index of all modules, which would take longer than to read a single one.
    modules
    |> Enum.chunk_every(@read_at_once)
    |> Task.async_stream(
      fn modules -> Enum.each(modules, &readable?(beam, &1)) end,
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()
  end

  @doc "A function in the intermediate language, or `nil`."
  @spec function(t, Core.id()) :: Core.function_ir() | nil
  def function(beam, {module, _, _} = id), do: lookup(beam, module, {:function, id}, nil)

  @doc "All functions of a module in the intermediate language, including anonymous ones."
  @spec functions(t, module) :: [{Core.id(), Core.function_ir()}]
  def functions(beam, module) do
    for id <- lookup(beam, module, {:functions, module}, []), do: {id, function(beam, id)}
  end

  @doc """
  What can be known about a module as a whole without asking, see `ask/2`: its declarations, whether
  it is a protocol or implements one, and its functions if nothing else is known.
  """
  @spec interface(t, module) :: term
  def interface(beam, module) do
    attributes = Keyword.take(attributes(beam.index[module]), [:__impl__, :__protocol__])
    unreadable = if not readable?(beam, module), do: Enum.sort(defined(beam, module))
    {declarations(beam, module), attributes, unreadable}
  end

  @type question :: {:exports, module} | {:spec, mfa} | {:types, module}

  @doc """
  Returns something about a module that is not part of what its functions do: what it exports, the
  specification of a function or the definitions of its types.

  Results may depend on the answer, so `asked/1` returns all questions.
  """
  @spec ask(t, question) :: term
  def ask(beam, question), do: memoize(beam, {:asked, question}, fn -> answer(beam, question) end)

  @doc "All questions given to `ask/2`."
  @spec asked(t) :: [question]
  def asked(beam), do: List.flatten(:ets.match(beam.table, {{:asked, :"$1"}, :_}))

  defp answer(beam, {:exports, module}), do: exports(beam, module)

  defp answer(beam, {:spec, {module, _, _} = id}),
    do: for(spec <- lookup(beam, module, {:spec, id}, []), do: without_sites(spec))

  defp answer(beam, {:types, module}) do
    for {name, type, params} <- lookup(beam, module, {:types, module}, []),
        into: %{},
        do: {{name, length(params)}, without_sites(type)}
  end

  defp without_sites(type), do: :erl_parse.map_anno(fn _ -> 0 end, type)

  @irrelevant_options [
    :inline,
    :verbose,
    :report,
    :report_errors,
    :report_warnings,
    :warnings_as_errors
  ]

  # How far a parameter is followed that is merely passed on.
  @max_passed 3

  @doc """
  How the types of parameters are tested by a function, or by those it passes them on to.
  """
  @spec type_tests(t, Ineffective.Core.id()) :: %{
          non_neg_integer => [Ineffective.Core.type_test()]
        }
  def type_tests(beam, id) do
    memoize(beam, {:type_tests, id}, fn ->
      beam
      |> type_tests(id, @max_passed)
      |> Enum.uniq()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    end)
  end

  defp type_tests(beam, id, depth) do
    case function(beam, id) do
      %{selectors: %{types: types, passed: passed}} when depth > 0 ->
        # Looks up every function once.
        passed
        |> Enum.group_by(&elem(&1, 1))
        |> Enum.flat_map(fn {callee, passed} ->
          tests = type_tests(beam, callee, depth - 1)
          for {index, _, position} <- passed, {^position, test} <- tests, do: {index, test}
        end)
        |> Enum.concat(types)

      %{selectors: %{types: types}} ->
        types

      nil ->
        []
    end
  end

  @doc "Whether a function is defined."
  def function?(beam, {module, _, _} = id),
    do: readable?(beam, module) and :ets.member(beam.table, {:function, id})

  @doc "Whether a function is implemented in native code."
  def native?(beam, id),
    do: memoize(beam, {:native, id}, fn -> match?(%{body: :native}, function(beam, id)) end)

  @doc "The exported functions of a module."
  @spec exports(t, module) :: [{atom, arity}]
  def exports(beam, module), do: lookup(beam, module, {:exports, module}, [])

  @doc "Whether a function is exported."
  def exported?(beam, {module, _, _} = id) do
    exported? = readable?(beam, module) and :ets.member(beam.table, {:export, id})
    if not exported?, do: :ets.insert(beam.table, {{:missing, id}})
    exported?
  end

  @doc """
  Whether a module has such a function, or may have one as the module is missing.

  Other than `exported?/2`, this does not need the code of the module, which takes long to read.
  """
  @spec may_export?(t, mfa) :: boolean
  def may_export?(beam, {module, name, arity} = id) do
    memoize(beam, {:may_export, id}, fn ->
      exports = memoize(beam, {:defined, module}, fn -> MapSet.new(defined(beam, module)) end)
      found? = {name, arity} in exports
      if not found?, do: :ets.insert(beam.table, {{:missing, id}})
      found? or not exists?(beam, module)
    end)
  end

  @doc "All modules with a function of that name, and its arities. See also `limit_to/3`."
  @spec exporters(t, atom) :: %{module => [arity]}
  def exporters(beam, name) do
    memoize(beam, {:exporters, name}, fn ->
      memoize(beam, :names_exported, fn ->
        :ets.insert(beam.table, read_exporters(beam))
        true
      end)

      case :ets.lookup(beam.table, {:exported_by, name}) do
        [{_, exporters}] -> Map.new(exporters)
        [] -> %{}
      end
    end)
  end

  defp read_exporters(beam) do
    beam.index
    |> Enum.filter(fn {_module, file} -> loaded?(beam, file) end)
    |> Task.async_stream(
      fn {module, file} ->
        case :beam_lib.chunks(file, [:exports, :attributes]) do
          {:ok, {_, exports: exports, attributes: attributes}} ->
            {module, attributes, Enum.group_by(exports, &elem(&1, 0), &elem(&1, 1))}

          _ ->
            {module, [], %{}}
        end
      end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, {module, attributes, exports}} ->
      if used?(beam, attributes),
        do: for({name, arities} <- exports, do: {{:exported_by, name}, {module, arities}}),
        else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.to_list()
  end

  @doc "The names given to `exporters/2`, with those of the given modules that were found."
  def exporters_asked(beam, modules) do
    for [name, exporters] <- :ets.match(beam.table, {{:exporters, :"$1"}, :"$2"}),
        do: {name, Map.take(exporters, modules)}
  end

  @doc "The exported functions of a module, even if it has no debug info."
  @spec defined(t, module) :: [{atom, arity}]
  def defined(beam, module) do
    with %{^module => file} <- beam.index,
         {:ok, {_, exports: exports}} <- :beam_lib.chunks(file, [:exports]) do
      exports
    else
      _ -> []
    end
  end

  @doc "The module with the given name and all modules below it."
  @spec below(t, String.t()) :: [module]
  def below(beam, prefix) do
    for module <- Map.keys(beam.index),
        name = Atom.to_string(module),
        name == prefix or String.starts_with?(name, prefix <> "."),
        do: module
  end

  @doc "The effects a function has and handles according to its code."
  @spec declared(t, Core.id()) :: {[atom], [atom]}
  def declared(beam, {module, _, _} = id), do: lookup(beam, module, {:declared, id}, {[], []})

  @doc "All attributes of a module which declare effects."
  @spec declarations(t, module) :: [term]
  def declarations(beam, module), do: lookup(beam, module, {:declarations, module}, [])

  @doc "Whether calling the function dispatches on the type of its first argument."
  def protocol_function?(beam, {module, name, arity}) do
    arity > 0 and name not in @protocol_meta and protocol?(beam, module)
  end

  @doc "Whether a module is a protocol."
  def protocol?(beam, module), do: lookup(beam, module, {:protocol, module}, nil) != nil

  @doc "Whether a protocol uses the implementation for `Any` if there is no other."
  def fallback_to_any?(beam, protocol),
    do: lookup(beam, protocol, {:protocol, protocol}, [])[:fallback_to_any] == true

  # An implementation for a struct that is not defined anywhere is never chosen.
  defp used?(beam, attributes) do
    type = attributes[:__impl__][:for]
    type == nil or type in @built_in_types or exists?(beam, type)
  end

  @doc "All implementations of a protocol by their type, except for structs which do not exist."
  @spec implementations(t, module) :: %{(type :: module) => module}
  def implementations(beam, protocol) do
    memoize(beam, {:implementations, protocol}, fn ->
      prefix = "#{protocol}."

      for {module, file} <- beam.index,
          String.starts_with?(Atom.to_string(module), prefix),
          attributes = attributes(file),
          attributes[:__impl__][:protocol] == protocol,
          used?(beam, attributes),
          into: %{},
          do: {attributes[:__impl__][:for], module}
    end)
  end

  @doc "The protocol a module implements, or `nil`."
  def implemented_protocol(beam, module),
    do: attributes(beam.index[module])[:__impl__][:protocol]

  defp attributes(file) do
    case :beam_lib.chunks(file, [:attributes]) do
      {:ok, {_, attributes: attributes}} -> attributes
      _ -> []
    end
  end

  @doc "Returns the result of a function, calling it only once per key."
  def memoize(beam, key, fun) do
    case :ets.lookup(beam.table, key) do
      [{_, result}] ->
        result

      [] ->
        result = fun.()
        :ets.insert(beam.table, {key, result})
        result
    end
  end

  defp lookup(beam, module, key, default) do
    with true <- readable?(beam, module),
         [{_, value}] <- :ets.lookup(beam.table, key) do
      value
    else
      _ -> default
    end
  end

  defp field_access(beam), do: memoize(beam, :field_access, &Core.field_access/0)

  # Returns whether a module is readable and which modules it mentions that do not exist, and those it
  # calls. What is known about it must not be used before, as it is not known to be needed.
  defp read(beam, module) do
    missing = :ets.new(:missing, [:private])

    try do
      exists? = &(is_map_key(beam.index, &1) or not :ets.insert(missing, {&1}))

      case read(beam, module, exists?) do
        {:ok, called} -> {{true, for({name} <- :ets.tab2list(missing), do: name)}, called}
        :error -> {{false, []}, []}
      end
    after
      :ets.delete(missing)
    end
  end

  defp read(beam, module, exists?) do
    with {:ok, {_, chunks}} <-
           :beam_lib.chunks(beam.index[module], [:debug_info, :exports, :attributes, :imports]),
         {:debug_info_v1, backend, data} when data != :none <- chunks[:debug_info],
         {:ok, core} <- backend.debug_info(:core_v1, module, with_relevant_options(data), []),
         {:ok, forms} <- backend.debug_info(:erlang_v1, module, data, []) do
      functions =
        for {id, function} <- Core.lower(core, exists?, field_access(beam)),
            do: {{:function, id}, function}

      :ets.insert(beam.table, functions)
      :ets.insert(beam.table, about(module, functions, chunks, forms))
      called = for {called, _, _} <- chunks[:imports], is_map_key(beam.index, called), do: called
      {:ok, Enum.uniq(called)}
    else
      _ -> :error
    end
  end

  defp about(module, functions, chunks, forms) do
    declarations = chunks[:attributes] |> Keyword.get_values(:ineffective) |> Enum.concat()

    declared =
      for {{name, arity}, effects, handled} when is_list(effects) and is_list(handled) <-
            declarations,
          reduce: %{} do
        declared ->
          Map.update(declared, {module, name, arity}, {effects, handled}, fn {before, others} ->
            {before ++ effects, others ++ handled}
          end)
      end

    types =
      for {:attribute, _, kind, type} when kind in [:type, :typep, :opaque, :nominal] <- forms,
          do: type

    Enum.concat([
      for({name, arity} <- chunks[:exports], do: {{:export, {module, name, arity}}}),
      for({id, effects} <- declared, do: {{:declared, id}, effects}),
      for(
        {:attribute, _, :spec, {{name, arity}, specs}} <- forms,
        do: {{:spec, {module, name, arity}}, specs}
      ),
      for(
        [_ | _] = protocol <- [chunks[:attributes][:__protocol__]],
        do: {{:protocol, module}, protocol}
      ),
      [
        {{:exports, module}, chunks[:exports]},
        {{:functions, module}, for({{:function, id}, _} <- functions, do: id)},
        {{:types, module}, types},
        {{:declarations, module}, declarations}
      ]
    ])
  end

  # With inlining, some calls would already be replaced by the body of the called function, and with
  # them the effects declared for it. Warnings were up to whoever compiled the module. They would be
  # printed, or even treated as errors.
  defp with_relevant_options({:elixir_v1, %{compile_opts: options} = definition, specs}),
    do: {:elixir_v1, %{definition | compile_opts: relevant_options(options)}, specs}

  defp with_relevant_options({forms, options}) when is_list(forms) do
    forms =
      Enum.map(forms, fn
        {:attribute, line, :compile, options} ->
          {:attribute, line, :compile, options |> List.wrap() |> relevant_options()}

        form ->
          form
      end)

    {forms, relevant_options(options)}
  end

  defp with_relevant_options(data), do: data

  defp relevant_options(options),
    do: Enum.reject(options, &(&1 in @irrelevant_options or match?({:inline, _}, &1)))
end
