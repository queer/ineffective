defmodule Ineffective.GuardTest do
  use ExUnit.Case, async: true

  alias Ineffective.{Beam, EffectCase, Guard, Value}

  @guards [
    "is_atom(x)",
    "is_binary(x)",
    "is_bitstring(x)",
    "is_boolean(x)",
    "is_float(x)",
    "is_function(x)",
    "is_function(x, 1)",
    "is_integer(x)",
    "is_list(x)",
    "is_map(x)",
    "is_nil(x)",
    "is_number(x)",
    "is_pid(x)",
    "is_reference(x)",
    "is_tuple(x)",
    "is_struct(x)",
    "is_struct(x, Date)",
    "is_exception(x)",
    "is_exception(x, KeyError)",
    "is_map_key(x, :a)",
    "x == :a",
    "x != :a",
    "x === nil",
    "x == 1",
    "x in [:a, :b, 1]",
    "x not in [:a, nil]",
    "x > 1",
    "x.a == :b",
    "x.a != :b",
    "x.__struct__ == Date",
    "hd(x) == :a",
    "elem(x, 0) == :a",
    "not is_atom(x)",
    "not x",
    "not is_map_key(x, :a)",
    "x",
    "x and is_atom(x)",
    "is_atom(x) and x != :a",
    "is_list(x) or x == :a",
    "is_list(x) or hd(x) == :a",
    "is_map(x) and x.a == :b",
    "tuple_size(x) == 2",
    "tuple_size(x) == 2 or is_list(x)",
    "is_atom(x) when is_list(x)",
    "hd(x) == :a when is_integer(x)"
  ]

  test "agrees with what guards do" do
    guards = Enum.with_index(@guards)

    functions =
      Enum.map_join(guards, "\n", fn {guard, i} ->
        "def g#{i}(x) when #{guard}, do: true\ndef g#{i}(_), do: false"
      end)

    [{module, binary}] = EffectCase.compile("defmodule GuardSample do\n#{functions}\nend")
    {:module, ^module} = :code.load_binary(module, ~c"nofile", binary)
    beam = Beam.new([{module, binary}])

    outcomes =
      for {guard, i} <- guards, value <- values() do
        outcome = check(beam, {module, :"g#{i}", 1}, Value.from_term(value))
        expected = if apply(module, :"g#{i}", [value]), do: :yes, else: :no

        assert outcome in [expected, :maybe],
               "#{guard} is #{outcome} for #{inspect(value)}, expected #{expected}"

        outcome
      end

    # Always answering `:maybe` would be right, but of no use.
    assert Enum.count(outcomes, &(&1 != :maybe)) > length(outcomes) / 2
  end

  test "is undecided for joined and unknown values" do
    [compiled] =
      EffectCase.compile("defmodule GuardSample2 do\ndef g(x) when is_atom(x), do: x\nend")

    beam = Beam.new([compiled])
    check = &check(beam, {GuardSample2, :g, 1}, &1)

    assert check.(Value.opaque()) == :maybe
    assert check.(Value.kind(:data)) == :maybe
    assert check.(Value.join(Value.atom(:a), Value.kind(:integer))) == :maybe
    assert check.(Value.join(Value.atom(:a), Value.kind(:atom))) == :yes
    assert check.(Value.kind(:integer)) == :no
  end

  defp values do
    [
      :a,
      :b,
      nil,
      true,
      false,
      1,
      2,
      1.0,
      "a",
      <<1::1>>,
      [],
      [:a],
      [1 | 2],
      {},
      {:a},
      {:a, 1},
      %{},
      %{a: :b},
      %{a: :c},
      %{b: 1},
      %{1 => 2},
      ~D[2020-01-01],
      ~T[10:00:00],
      %KeyError{key: :a},
      &String.length/1,
      self()
    ]
  end

  # The guard of the first clause, whose pattern is a variable.
  defp check(beam, id, value) do
    {:case, {:var, param}, [{[{:var, name}], guard, _} | _]} = Beam.function(beam, id).body
    Guard.check(guard, %{param => value, name => value})
  end
end
