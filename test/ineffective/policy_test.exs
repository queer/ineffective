defmodule Ineffective.PolicyTest do
  use ExUnit.Case, async: true

  alias Ineffective.Policy

  defp allowed?(rules, id, effect), do: Policy.check(Policy.parse!(rules), id, effect) == :ok

  @total {MyApp.Core.Cart, :total, 1}

  test "everything is allowed without a rule" do
    assert allowed?([], @total, :io)
    assert allowed?([], @total, :dynamic)
    assert allowed?([{"Other.*", deny: :all}], @total, :io)
  end

  test "patterns" do
    for pattern <-
          ["*", "MyApp.*", "MyApp.Core.*", "MyApp.Core.Cart.*", "MyApp.Core.Cart"] ++
            ["MyApp.Core.Cart.total/1"] do
      refute allowed?([{pattern, deny: [:io]}], @total, :io), pattern
      assert allowed?([{pattern, deny: [:io]}], @total, :fs), pattern
    end

    for pattern <- [
          "MyApp.Core",
          "MyApp.Co.*",
          "MyApp.Core.Cart.total/2",
          "MyApp.Core.Cart.sum/1"
        ],
        do: assert(allowed?([{pattern, deny: [:io]}], @total, :io), pattern)
  end

  test "erlang modules and unusual function names" do
    refute allowed?([{":my_mod", deny: :all}], {:my_mod, :f, 0}, :io)
    refute allowed?([{":my_mod.f/0", deny: :all}], {:my_mod, :f, 0}, :io)
    refute allowed?([{"A.valid?/1", deny: :all}], {A, :valid?, 1}, :io)
    refute allowed?([{"A.+/2", deny: :all}], {A, :+, 2}, :io)
    refute allowed?([{"A.../2", deny: :all}], {A, :.., 2}, :io)
  end

  test "the most specific rule mentioning an effect decides, in any order" do
    rules = [
      {"*", deny: [:os]},
      {"MyApp.Core.*", deny: :all, allow: [:raise]},
      {"MyApp.Core.Cart", allow: [:time]},
      {"MyApp.Core.Cart.total/1", deny: [:time]}
    ]

    for rules <- [rules, Enum.reverse(rules)] do
      refute allowed?(rules, @total, :time)
      assert allowed?(rules, {MyApp.Core.Cart, :other, 1}, :time)
      assert allowed?(rules, @total, :raise)
      refute allowed?(rules, @total, :io)
      refute allowed?(rules, {Other, :f, 0}, :os)
      assert allowed?(rules, {Other, :f, 0}, :io)
    end
  end

  test "allowing all makes an exception from a wider rule" do
    rules = [{"MyApp.*", deny: :all}, {"MyApp.Core.*", allow: :all, deny: [:net]}]
    assert allowed?(rules, @total, :io)
    refute allowed?(rules, @total, :net)
  end

  test "unknown effects are denied where anything is" do
    refute allowed?([{"*", deny: [:io]}], @total, :dynamic)
    assert allowed?([{"*", deny: [:io], allow: [:dynamic]}], @total, :dynamic)
    assert allowed?([{"*", allow: [:io]}], @total, :dynamic)
    assert allowed?([{"*", deny: :all}, {"MyApp.Core.*", allow: :all}], @total, :dynamic)
    refute allowed?([{"*", deny: :all}, {"MyApp.Core.*", allow: [:io]}], @total, :dynamic)
    refute allowed?([{"MyApp.Core.*", allow: :all, deny: [:io]}], @total, :dynamic)
  end

  test "invalid rules raise" do
    for rules <- [
          :all,
          [{"A", :deny}],
          [{A, deny: :all}],
          [{"A", forbid: [:io]}],
          [{"A", deny: [:oi]}],
          [{"A", deny: :io}],
          [{"a.b", deny: :all}],
          [{"", deny: :all}],
          [{"A.*.B", deny: :all}],
          [{"A.f", deny: :all}],
          [{"A", deny: [:io], allow: [:io]}],
          [{"A", deny: :all, allow: :all}],
          [{"A", deny: [:io]}, {"A", allow: [:fs]}]
        ],
        do: assert_raise(ArgumentError, fn -> Policy.parse!(rules) end)
  end
end
