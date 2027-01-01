defmodule Ineffective.ValueTest do
  use ExUnit.Case, async: true

  alias Ineffective.Value

  @f {:m, :f, 1}
  @g {:m, :g, 1}

  defp samples do
    fun = Value.fun(@f, [Value.atom(:a)])
    symbol = Value.param(0)

    [
      Value.none(),
      Value.atom(:a),
      Value.boolean(),
      Value.kind(:integer),
      Value.opaque([:dynamic]),
      Value.items([]),
      Value.items([fun, Value.atom(:b)]),
      Value.list(fun),
      Value.tuple([Value.atom(:ok), fun]),
      Value.map(%{a: fun}, Value.kind(:integer)),
      Value.from_term(%{__struct__: Some, a: 1}),
      fun,
      symbol,
      Value.project(symbol, :head),
      Value.result(:apply, symbol, [fun])
    ]
  end

  test "join is commutative, associative, idempotent and has a neutral element" do
    for a <- samples(), b <- samples() do
      assert Value.join(a, b) == Value.join(b, a)
      assert Value.join(a, a) == a
      assert Value.join(a, Value.none()) == a

      for c <- samples(),
          do: assert(Value.join(Value.join(a, b), c) == Value.join(a, Value.join(b, c)))
    end
  end

  test "normalizing and widening keep all capabilities" do
    for a <- samples(), b <- samples() do
      value = Value.tuple([Value.join(a, b), Value.list(a)])
      capabilities = Value.capabilities(value)
      assert Value.capabilities(Value.normalize(value)) == capabilities
      assert Value.capabilities(Value.normalize(value, 1)) == capabilities
      assert Value.capabilities(Value.widen(value)) == capabilities
    end
  end

  test "widening keeps what was known before, even if joining has lost it" do
    given = fn names ->
      names = names |> Enum.map(&Value.atom/1) |> Value.join()
      Value.tuple([Value.atom(Some), names, Value.items([])])
    end

    previous = given.([:f])
    joined = Value.join(previous, given.(for n <- 1..20, do: :"f#{n}"))
    named = Value.capabilities(previous)

    # So many names are not told apart anymore.
    refute MapSet.subset?(named, Value.capabilities(joined))
    assert MapSet.subset?(named, Value.capabilities(Value.flatten(joined, previous)))
  end

  test "normalizing is idempotent" do
    for a <- samples(), b <- samples() do
      value = Value.normalize(Value.tuple([Value.join(a, b)]))
      assert Value.normalize(value) == value
    end
  end

  test "projecting selects parts" do
    value = Value.from_term({:ok, %{list: [:a, :b]}})
    list = value |> Value.project({:elem, 1}) |> Value.project({:key, :list})
    assert Value.project(list, :head) == Value.atom(:a)
    assert Value.elements(list) == Value.join(Value.atom(:a), Value.atom(:b))
    assert Value.project(value, {:elem, 2}) == Value.none()
  end

  test "projecting by tag leaves out tuples with another one" do
    tag = &Value.project(&1, {:tag, :a})
    pair = &Value.tuple([&1, Value.fun(@f)])

    assert tag.(pair.(Value.atom(:a))) == pair.(Value.atom(:a))
    assert tag.(pair.(Value.atom(:b))) == Value.none()
    assert tag.(pair.(Value.kind(:integer))) == Value.none()
    assert tag.(Value.tuple([])) == Value.none()

    symbol = Value.project(Value.param(0), {:type, :atom})

    for first <- [Value.boolean() |> Value.join(Value.atom(:a)), Value.kind(:atom), symbol] do
      assert tag.(pair.(first)) == pair.(first)
    end
  end

  test "projecting an opaque value keeps its capabilities" do
    opaque = Value.opaque([{:fun, @f}])
    assert Value.project(opaque, {:elem, 0}) == opaque
  end

  test "functions containing themselves are finite" do
    grow = fn inner -> Value.fun(@f, [Value.join(inner, Value.fun(@g))]) end
    twice = Value.normalize(grow.(grow.(Value.none())))
    assert twice == Value.normalize(grow.(twice))
    assert Value.capabilities(twice) == MapSet.new([{:fun, @f}, {:fun, @g}])
  end

  test "a join of a struct and a map remembers that it may be no struct" do
    joined = Value.join(Value.from_term(%{__struct__: Some}), Value.map(%{}))

    assert Value.project(joined, {:key, :__struct__}) ==
             Value.join(Value.atom(Some), Value.atom(nil))
  end
end
