defmodule Ineffective.TrustedTest do
  use ExUnit.Case, async: true

  alias Ineffective.{Primitive, Trusted}

  test "every function implemented in C is classified" do
    unknown =
      for id <- :erlang.system_info(:snifs),
          Trusted.get(id) == nil,
          not Primitive.primitive?(id),
          do: id

    assert unknown == []
  end

  test "only known labels are used" do
    for id <- :erlang.system_info(:snifs), entry = Trusted.get(id) do
      assert entry.labels -- Trusted.labels() == []
    end
  end
end
