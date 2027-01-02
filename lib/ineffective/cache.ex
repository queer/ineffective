defmodule Ineffective.Cache do
  @moduledoc """
  Keeps summaries between runs.

  Most of the time is spent on Elixir, OTP and dependencies, which rarely change. Nothing is kept
  unless

    * the files of all but the checked modules, the assumptions and the declared effects are the
      same,
    * the same protocols are implemented by the checked modules,
    * nothing that was looked up, but did not exist, is now part of the checked modules, and
    * where any module with some function could be meant, the checked ones with it are the same.

  Summaries which do not depend on the checked modules are valid then. All others are if none of the
  functions they depend on has changed, unless something changed for a module as a whole: its types,
  specifications or exports, as far as they were used, or its declared effects.

  Lines do not count as a change. Where functions were only moved, the origins of effects are
  updated. If an effect has several origins, another one may be found than without a cache.
  """

  alias Ineffective.{Beam, Core, Effects, Solver}

  @version 18

  # `inner` are the summaries which depend on the checked modules, and `dependents` which of these
  # use a given one. `modules` describes the checked modules, and `new?` tells whether these have
  # changed since this was stored.
  @type t :: %{
          summaries: Solver.summaries(),
          inner: MapSet.t(Solver.key()),
          dependents: %{Solver.key() => MapSet.t(Solver.key())},
          modules: term,
          new?: boolean
        }

  @doc "Returns what is stored in a file and still valid."
  @spec load(Path.t(), Beam.t(), [module], term) :: t
  def load(path, beam, modules, configuration) do
    key = key(beam, modules, configuration)
    now = describe(beam, modules)

    with {:ok, binary} <- File.read(path),
         {:ok, {^key, missing, exporters, answers, known}} <- decode(binary),
         false <- Enum.any?(missing, &found?(beam, &1)),
         true <- Enum.all?(exporters, &same_exporters?(beam, modules, &1)) do
      Beam.add_missing(beam, missing)
      # Asks everything again, as the answers also have to be stored the next time.
      same_answers? = Enum.reduce(answers, true, &(same_answer?(beam, &1) and &2))

      updated =
        if same_answers? and known.modules.interfaces == now.interfaces,
          do: update(known, now),
          else: %{drop(known, known.inner) | modules: now}

      %{updated | new?: known.modules != now}
    else
      _ -> %{summaries: %{}, inner: MapSet.new(), dependents: %{}, modules: now, new?: true}
    end
  end

  @doc """
  Stores all summaries which are in use, and returns them.

  `known` is what `load/4` returned, and `functions` are those to check. Nothing is written if
  nothing is new.
  """
  @spec store(Path.t(), Beam.t(), [module], term, [mfa], t, Solver.result()) ::
          Solver.summaries()
  def store(path, beam, modules, configuration, functions, known, result) do
    checked = MapSet.new(modules)
    inner = for key <- Map.keys(result.summaries), module(key) in checked, do: key
    inner = reachable(inner, result.dependents)
    used = reachable(functions, dependencies(result.dependents, inner))
    unused = MapSet.difference(inner, used)
    summaries = Map.drop(result.summaries, MapSet.to_list(unused))

    dependents =
      for {key, dependents} <- result.dependents,
          key in used,
          into: %{},
          do: {key, MapSet.intersection(dependents, used)}

    if known.new? or map_size(summaries) != map_size(known.summaries) do
      new = %{known | summaries: summaries, inner: used, dependents: dependents, new?: false}

      # Functions missing in other modules will not appear, as the files are the same.
      missing =
        Enum.filter(Beam.missing(beam), fn
          {module, _, _} -> module in checked
          _module -> true
        end)

      exporters = Beam.exporters_asked(beam, modules)
      key = key(beam, modules, configuration)
      content = {key, missing, exporters, answers(beam, checked), new}
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, :erlang.term_to_binary(content, compressed: 1))
    end

    summaries
  end

  ## Changes

  # The checked modules, and their functions with the sites in them.
  defp describe(beam, modules) do
    functions =
      for module <- modules,
          exports = MapSet.new(Beam.defined(beam, module)),
          {{_, name, arity} = id, function} <- Beam.functions(beam, module),
          into: %{} do
        {function, sites} = Core.split_sites(function)
        passed_to = for {_, callee, _} <- function.selectors.passed, uniq: true, do: callee

        {id,
         %{hash: hash({function, {name, arity} in exports}), passed_to: passed_to, sites: sites}}
      end

    %{interfaces: Map.new(modules, &{&1, hash(Beam.interface(beam, &1))}), functions: functions}
  end

  defp same_answer?(beam, {question, hash}), do: hash(Beam.ask(beam, question)) == hash

  # What was asked about the checked modules.
  defp answers(beam, checked) do
    for {_, about} = question <- Beam.asked(beam),
        module(about) in checked,
        do: {question, hash(Beam.ask(beam, question))}
  end

  defp update(known, now) do
    before = known.modules

    moved =
      for {id, %{hash: hash, sites: sites}} <- before.functions,
          %{^id => %{hash: ^hash, sites: new}} <- [now.functions],
          moved = moved(sites, new),
          into: %{},
          do: {id, moved}

    changed = for id <- Map.keys(before.functions), not is_map_key(moved, id), do: id
    changed = with_callers(MapSet.new(changed), before.functions)
    keys = Enum.filter(known.inner, &(function(&1) in changed))

    %{drop(known, reachable(keys, known.dependents)) | modules: now}
    |> move(Map.reject(moved, fn {_, sites} -> sites == %{} end))
  end

  defp drop(known, keys) do
    %{
      known
      | summaries: Map.drop(known.summaries, MapSet.to_list(keys)),
        inner: MapSet.difference(known.inner, keys),
        dependents:
          for {key, dependents} <- known.dependents, key not in keys, into: %{} do
            {key, MapSet.difference(dependents, keys)}
          end
    }
  end

  # How a function is called depends on how those it passes its arguments to treat them.
  defp with_callers(changed, functions) do
    callers =
      for {id, %{passed_to: passed_to}} <- functions,
          id not in changed,
          Enum.any?(passed_to, &(&1 in changed)),
          into: changed,
          do: id

    if MapSet.size(callers) == MapSet.size(changed),
      do: changed,
      else: with_callers(callers, functions)
  end

  # Where the sites in a function are now, or `nil` if this is ambiguous as a line has been split.
  defp moved(sites, new) do
    pairs = sites |> Enum.zip(new) |> Enum.uniq()
    moved = Map.new(pairs)
    if map_size(moved) == length(pairs), do: Map.reject(moved, fn {site, new} -> site == new end)
  end

  defp move(known, moved) when moved == %{}, do: known

  defp move(known, moved) do
    summaries =
      for key <- known.inner, reduce: known.summaries do
        summaries ->
          Map.update!(summaries, key, fn summary ->
            %{
              summary
              | effects: Effects.map_origins(summary.effects, &move(&1, function(key), moved))
            }
          end)
      end

    %{known | summaries: summaries}
  end

  # Every site of an origin is in the function called before.
  defp move(origin, caller, moved) do
    {origin, _} =
      Enum.map_reduce(origin, caller, fn {site, callee}, caller ->
        {{moved[caller][site] || site, callee}, callee}
      end)

    origin
  end

  ## Validity

  defp found?(beam, {module, _, _} = id),
    do: Beam.exists?(beam, module) and Beam.may_export?(beam, id)

  defp found?(beam, module), do: Beam.exists?(beam, module)

  defp same_exporters?(beam, modules, {name, exporters}),
    do: beam |> Beam.exporters(name) |> Map.take(modules) == exporters

  defp decode(binary) do
    {:ok, :erlang.binary_to_term(binary)}
  rescue
    ArgumentError -> :error
  end

  defp key(beam, modules, configuration) do
    modules = MapSet.new(modules)
    files = for {module, file} <- beam.index, module not in modules, do: {module, stat(file)}

    implementations =
      for module <- modules, Beam.implemented_protocol(beam, module) != nil, do: module

    hash({@version, Enum.sort(files), beam.loaded, configuration, Enum.sort(implementations)})
  end

  defp stat(binary) when is_binary(binary), do: hash(binary)

  defp stat(file) do
    %{size: size, mtime: mtime} = File.stat!(file)
    {file, size, mtime}
  end

  defp hash(term), do: :erlang.md5(:erlang.term_to_binary(term, [:deterministic]))

  ## Dependencies

  defp module(key) when is_atom(key), do: key

  defp module(key) do
    with {module, _, _} <- function(key), do: module
  end

  # `same_exporters?/3` takes care of any module.
  defp function({kind, _, _}) when kind in [:any_module, :any_struct], do: nil
  defp function({:any_function, module, arity}), do: {module, :any, arity}
  defp function({:reach, key}), do: function(key)
  defp function({:variant, id, _}), do: id
  defp function({_, _, _} = id), do: id

  # What each of the given summaries uses.
  defp dependencies(dependents, keys) do
    pairs = for {key, users} <- dependents, key in keys, user <- users, do: {user, key}
    Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))
  end

  # The given summaries, and all that is found by following `edges`.
  defp reachable(keys, edges, seen \\ MapSet.new())
  defp reachable([], _edges, seen), do: seen

  defp reachable([key | rest], edges, seen) do
    if key in seen do
      reachable(rest, edges, seen)
    else
      more = edges |> Map.get(key, []) |> Enum.to_list()
      reachable(more ++ rest, edges, MapSet.put(seen, key))
    end
  end
end
