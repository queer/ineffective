defmodule Ineffective.Spec do
  @moduledoc """
  Derives the abstract result of a function from its typespec.

  Only the specs of Elixir and OTP are used. Those of other code may be wrong, and are never needed.
  """

  alias Ineffective.{Beam, Value}

  @max_type_depth 5

  @doc """
  The result of a function according to its spec.

  `unknown` is the value used for types which could be anything, and if there is no spec.
  """
  @spec result(Beam.t(), Ineffective.Core.id(), Value.t()) :: Value.t()
  def result(beam, {module, name, arity} = id, unknown) do
    Beam.memoize(beam, {:spec, id, unknown}, fn ->
      beam |> Beam.forms(module) |> result_of_forms({name, arity}, unknown)
    end)
  end

  @doc """
  The result of a function if its spec only allows strings, numbers and the like.
  """
  @spec primitive_result(Beam.t(), Ineffective.Core.id()) :: {:ok, Value.t()} | :error
  def primitive_result(beam, id) do
    result = result(beam, id, Value.opaque())

    if result != Value.none() and
         Enum.all?(result, &match?({{:kind, kind}, _} when kind != :atom, &1)),
       do: {:ok, result},
       else: :error
  end

  defp result_of_forms(forms, function, unknown) do
    types =
      for {:attribute, _, kind, {name, type, params}} when kind in [:type, :typep, :opaque] <-
            forms,
          into: %{},
          do: {{name, length(params)}, type}

    specs = for {:attribute, _, :spec, {^function, specs}} <- forms, spec <- specs, do: spec

    if specs == [],
      do: unknown,
      else: specs |> Enum.map(&spec_result(&1, types, unknown)) |> Value.join()
  end

  defp spec_result({:type, _, :bounded_fun, [fun, constraints]}, types, unknown) do
    vars =
      for {:type, _, :constraint, [{:atom, _, :is_subtype}, [{:var, _, name}, type]]} <-
            constraints,
          into: %{},
          do: {name, type}

    {:type, _, :fun, [_params, result]} = fun
    value(result, %{types: types, vars: vars, unknown: unknown}, @max_type_depth)
  end

  defp spec_result({:type, _, :fun, [_params, result]}, types, unknown),
    do: value(result, %{types: types, vars: %{}, unknown: unknown}, @max_type_depth)

  defp value(_type, env, 0), do: env.unknown
  defp value({:atom, _, atom}, _env, _depth), do: Value.atom(atom)
  defp value({:integer, _, _}, _env, _depth), do: Value.kind(:integer)
  defp value({:ann_type, _, [_var, type]}, env, depth), do: value(type, env, depth)

  defp value({:var, _, name}, env, depth) do
    case env.vars do
      %{^name => type} -> value(type, env, depth - 1)
      %{} -> env.unknown
    end
  end

  defp value({:user_type, _, name, args}, env, depth) do
    case Map.fetch(env.types, {name, length(args)}) do
      {:ok, type} -> value(type, %{env | vars: %{}}, depth - 1)
      :error -> env.unknown
    end
  end

  defp value({:remote_type, _, [{:atom, _, String}, {:atom, _, :t}, []]}, _env, _depth),
    do: Value.kind(:bitstring)

  defp value({:type, _, :union, types}, env, depth),
    do: types |> Enum.map(&value(&1, env, depth)) |> Value.join()

  defp value({:type, _, :tuple, elements}, env, depth) when is_list(elements),
    do: elements |> Enum.map(&value(&1, env, depth - 1)) |> Value.tuple()

  defp value({:type, _, name, [element]}, env, depth) when name in [:list, :nonempty_list],
    do: Value.list(value(element, env, depth - 1))

  defp value({:type, _, name, _args}, env, _depth) do
    cond do
      name in [
        :integer,
        :non_neg_integer,
        :pos_integer,
        :neg_integer,
        :byte,
        :char,
        :arity,
        :range
      ] ->
        Value.kind(:integer)

      name in [:float, :pid, :port, :reference] ->
        Value.kind(name)

      name in [:number, :op] ->
        Value.join(Value.kind(:integer), Value.kind(:float))

      name in [:atom, :module, :node] ->
        Value.kind(:atom)

      name == :boolean ->
        Value.boolean()

      name in [:binary, :bitstring, :nonempty_binary, :nonempty_bitstring] ->
        Value.kind(:bitstring)

      name in [:string, :nonempty_string] ->
        Value.list(Value.kind(:integer))

      name == nil ->
        Value.items([])

      name in [:iolist, :iodata] ->
        Value.opaque()

      name in [:no_return, :none] ->
        Value.none()

      true ->
        env.unknown
    end
  end

  defp value(_type, env, _depth), do: env.unknown
end
