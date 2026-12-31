defmodule Ineffective.Memo do
  @moduledoc """
  Remembers outcomes of calls for as long as the summaries they are based on stay the same.

  Functions are evaluated several times, and many of them make the same calls. An outcome is kept
  with the keys of all summaries used for it, and with the time it was last known to be valid. It is
  outdated if one of the summaries has changed since.

  There are two generations of outcomes. Once the recent one is full it replaces the old one, whose
  remaining outcomes are forgotten. Using an old outcome makes it a recent one.

  It also keeps sets which are computed from a summary. Those of many summaries are equal, which
  is known without comparing them, as they are numbered.
  """

  @max_recent 1_000

  defstruct recent: %{}, old: %{}, now: 0, changed: %{}, sets: %{}, numbers: %{}

  @type t :: %__MODULE__{}

  @doc "Returns an outcome and the summaries it is based on, unless it is unknown or outdated."
  @spec fetch(t, term) :: {:ok, term, MapSet.t(), t} | :error
  def fetch(memo, key) do
    with {:ok, {outcome, depends, time}} <- find(memo, key),
         true <- time == memo.now or Enum.all?(depends, &(Map.get(memo.changed, &1, 0) <= time)) do
      {:ok, outcome, depends, put(memo, key, outcome, depends)}
    else
      _ -> :error
    end
  end

  defp find(memo, key) do
    with :error <- Map.fetch(memo.recent, key), do: Map.fetch(memo.old, key)
  end

  @spec put(t, term, term, MapSet.t()) :: t
  def put(memo, key, outcome, depends) do
    entry = {outcome, depends, memo.now}

    if map_size(memo.recent) < @max_recent,
      do: %{memo | recent: Map.put(memo.recent, key, entry)},
      else: %{memo | recent: %{key => entry}, old: memo.recent}
  end

  @doc "Notes that a summary has changed."
  @spec changed(t, term) :: t
  def changed(memo, summary) do
    now = memo.now + 1

    %{
      memo
      | now: now,
        changed: Map.put(memo.changed, summary, now),
        sets: Map.delete(memo.sets, summary)
    }
  end

  @doc "Returns a tuple of the sets computed from a summary, each as `{number, set}`."
  @spec sets(t, term, (-> [MapSet.t()])) :: {tuple, t}
  def sets(memo, summary, compute) do
    case memo.sets do
      %{^summary => sets} ->
        {sets, memo}

      %{} ->
        {sets, numbers} = Enum.map_reduce(compute.(), memo.numbers, &number/2)
        sets = List.to_tuple(sets)
        {sets, %{memo | sets: Map.put(memo.sets, summary, sets), numbers: numbers}}
    end
  end

  # Returns the known set, so that there is only one of them in memory.
  defp number(set, numbers) do
    case numbers do
      %{^set => numbered} -> {numbered, numbers}
      %{} -> {{map_size(numbers), set}, Map.put(numbers, set, {map_size(numbers), set})}
    end
  end
end
