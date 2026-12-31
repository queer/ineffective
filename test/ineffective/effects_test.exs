defmodule Ineffective.EffectsTest do
  use ExUnit.Case, async: true

  alias Ineffective.{Effects, Value}

  test "calls which become the same when something is handled keep all arguments" do
    head = Value.param(0)
    [one, two] = for name <- [:one, :two], do: Value.atom(name)
    origin = [{{"a.ex", 1}, {:latent, :apply}}]
    handled = [in_process: :billing]

    effects =
      Effects.join(
        Effects.handle(Effects.latent(:apply, head, [one], origin), handled),
        Effects.latent(:apply, head, [two], origin)
      )

    assert map_size(effects.latent) == 2

    for result <- [Effects.handle(effects, handled), Effects.declare(effects, handled)] do
      assert %{{:apply, ^head, ^handled} => {[argument], _origin}} = result.latent
      assert map_size(result.latent) == 1
      assert argument == Value.join(one, two)
    end
  end
end
