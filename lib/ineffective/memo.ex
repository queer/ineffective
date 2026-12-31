defmodule Ineffective.Memo do
  @moduledoc """
  Remembers outcomes of calls for as long as the summaries they are based on stay the same.

  Functions are evaluated several times, and many of them make the same calls. An outcome is kept
  with the keys of all summaries used for it, and with the time it was last known to be valid. It is
  outdated if one of the summaries has changed since.

  There are two generations of outcomes. Once the recent one is full it replaces the old one, whose
  remaining outcomes are forgotten. Using an old outcome makes it a recent one.
  """

  @max_recent 1_000

  defstruct recent: %{}, old: %{}, now: 0, changed: %{}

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
    %{memo | now: now, changed: Map.put(memo.changed, summary, now)}
  end
end
