defmodule Ineffective.MemoTest do
  use ExUnit.Case, async: true

  alias Ineffective.Memo

  test "keeps an outcome until a summary it is based on changes" do
    memo = Memo.put(%Memo{}, :call, 1, MapSet.new([:a, :b]))
    assert {:ok, 1, depends, memo} = Memo.fetch(memo, :call)
    assert depends == MapSet.new([:a, :b])

    memo = Memo.changed(memo, :c)
    assert {:ok, 1, _, memo} = Memo.fetch(memo, :call)

    memo = Memo.changed(memo, :b)
    assert Memo.fetch(memo, :call) == :error

    # Computed again after the change.
    memo = Memo.put(memo, :call, 2, MapSet.new([:b]))
    assert {:ok, 2, _, _} = Memo.fetch(memo, :call)
  end

  test "forgets what was not used for long" do
    memo = Memo.put(%Memo{}, :used, 0, MapSet.new())
    memo = Memo.put(memo, :unused, 0, MapSet.new())

    memo =
      for i <- 1..20_000, reduce: memo do
        memo ->
          {:ok, 0, _, memo} = Memo.fetch(memo, :used)
          Memo.put(memo, i, i, MapSet.new())
      end

    assert {:ok, 0, _, _} = Memo.fetch(memo, :used)
    assert Memo.fetch(memo, :unused) == :error
    assert map_size(memo.recent) + map_size(memo.old) < 20_000
  end
end
