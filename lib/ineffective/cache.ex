defmodule Ineffective.Cache do
  @moduledoc """
  Keeps summaries of library functions between runs.

  Most of the time is spent on Elixir, OTP and dependencies, which rarely change. The summary of a
  function is kept if nothing it depends on belongs to the checked modules. It is valid as long as

    * the files of all other modules, the assumptions and the declared effects are the same,
    * the same protocols are implemented by the checked modules, and
    * nothing that was looked up, but did not exist, is now part of the checked modules, and
    * where any module with some function could be meant, the checked ones with it are the same.
  """

  alias Ineffective.{Beam, Solver}

  @version 5

  @doc "Returns the summaries stored in a file that are still valid."
  @spec load(Path.t(), Beam.t(), [module], term) :: Solver.summaries()
  def load(path, beam, modules, configuration) do
    key = key(beam, modules, configuration)

    with {:ok, binary} <- File.read(path),
         {:ok, {^key, missing, exporters, summaries}} <- decode(binary),
         false <- Enum.any?(missing, &found?(beam, &1)),
         true <- Enum.all?(exporters, &same_exporters?(beam, modules, &1)) do
      Beam.add_missing(beam, missing)
      summaries
    else
      _ -> %{}
    end
  end

  @doc """
  Stores the summaries that do not depend on the given modules.

  `known` are those returned by `load/4`. Nothing is written if there are no others.
  """
  @spec store(Path.t(), Beam.t(), [module], term, Solver.summaries(), Solver.result()) :: :ok
  def store(path, beam, modules, configuration, known, result) do
    %{summaries: all, dependents: dependents} = result
    checked = MapSet.new(modules)
    outside = for key <- Map.keys(all), module(key) in checked, do: key
    summaries = Map.drop(all, MapSet.to_list(dependents(outside, dependents)))

    if map_size(summaries) > map_size(known) do
      # Functions missing in other modules will not appear, as the files are the same.
      missing =
        Enum.filter(Beam.missing(beam), fn
          {module, _, _} -> module in checked
          _module -> true
        end)

      exporters = Beam.exporters_asked(beam, modules)
      content = {key(beam, modules, configuration), missing, exporters, summaries}
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, :erlang.term_to_binary(content, compressed: 1))
    end

    :ok
  end

  defp found?(beam, {_, _, _} = id), do: Beam.exported?(beam, id)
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

    :erlang.md5(
      :erlang.term_to_binary(
        {@version, Enum.sort(files), beam.loaded, configuration, Enum.sort(implementations)}
      )
    )
  end

  defp stat(binary) when is_binary(binary), do: :erlang.md5(binary)

  defp stat(file) do
    %{size: size, mtime: mtime} = File.stat!(file)
    {file, size, mtime}
  end

  # `same_exporters?/3` takes care of these.
  defp module({kind, _, _}) when kind in [:any_module, :any_struct], do: nil
  defp module({:any_function, module, _}), do: module
  defp module({:reach, key}), do: module(key)
  defp module({:variant, {module, _, _}, _}), do: module
  defp module({module, _, _}), do: module

  # The given summaries and everything that depends on them.
  defp dependents(keys, dependents, seen \\ MapSet.new())
  defp dependents([], _dependents, seen), do: seen

  defp dependents([key | rest], dependents, seen) do
    if key in seen do
      dependents(rest, dependents, seen)
    else
      more = dependents |> Map.get(key, []) |> Enum.to_list()
      dependents(more ++ rest, dependents, MapSet.put(seen, key))
    end
  end
end
