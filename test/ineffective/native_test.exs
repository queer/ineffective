defmodule Ineffective.NativeTest do
  use ExUnit.Case, async: true

  alias Ineffective.{Beam, Native, Primitive}

  setup do
    %{beam: Beam.new()}
  end

  test "every function implemented in the VM is classified", %{beam: beam} do
    unknown =
      for {module, _, _} = id <- :erlang.system_info(:snifs),
          Beam.readable?(beam, module),
          Beam.native?(beam, id),
          Native.labels(id) == nil,
          not Primitive.primitive?(id),
          do: id

    assert unknown == []
  end

  # Everything else is inferred, also if it is part of Elixir or Erlang.
  test "nothing that has code is listed", %{beam: beam} do
    listed =
      for {module, name} <- Native.names(),
          Beam.readable?(beam, module),
          ids = functions(beam, module, name),
          ids != [],
          not Enum.any?(ids, &Beam.native?(beam, &1)),
          do: {module, name}

    assert listed == []
  end

  test "only known labels are used" do
    for id <- :erlang.system_info(:snifs), labels = Native.labels(id) do
      assert labels -- Native.labels() == []
    end
  end

  defp functions(beam, module, {name, arity}),
    do: Enum.filter([{module, name, arity}], &Beam.function?(beam, &1))

  defp functions(beam, module, name) do
    for arity <- 0..20, id = {module, name, arity}, Beam.function?(beam, id), do: id
  end
end
