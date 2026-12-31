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

  test "nothing that has code is a primitive", %{beam: beam} do
    listed =
      for id <- Primitive.functions(),
          not Beam.native?(beam, id),
          not calls_itself?(Beam.function(beam, id), id),
          do: id

    assert listed == []
  end

  test "only known labels are used" do
    for id <- :erlang.system_info(:snifs), labels = Native.labels(id) do
      assert labels -- Native.labels() == []
    end
  end

  # Instructions of the VM such as `apply/2` are declared as functions which only call themselves.
  defp calls_itself?(%{params: params, body: {:call, _, module, name, args}}, {m, f, _}) do
    args == Enum.map(params, &{:var, &1}) and match?({:value, %{{:atom, ^m} => _}}, module) and
      match?({:value, %{{:atom, ^f} => _}}, name)
  end

  defp calls_itself?(_function, _id), do: false

  defp functions(beam, module, {name, arity}),
    do: Enum.filter([{module, name, arity}], &Beam.function?(beam, &1))

  defp functions(beam, module, name) do
    for arity <- 0..20, id = {module, name, arity}, Beam.function?(beam, id), do: id
  end
end
