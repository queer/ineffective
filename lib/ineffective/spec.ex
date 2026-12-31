defmodule Ineffective.Spec do
  @moduledoc """
  Describes values by the types in typespecs.

  Inference rarely needs these, as code tells more about a value than a type and is never outdated.
  Types are only used where there is nothing else to go by:

    * for the results of native functions, which have no code
    * for the parts of arguments and results which are completely unknown, such as those of a message.
      If a function expects a process identifier, an unknown argument is not a module to be called.

  This trusts typespecs, but they never overrule what is known about a value.
  """

  alias Ineffective.{Beam, Value}

  @max_type_depth 5

  @integers [
    :integer,
    :non_neg_integer,
    :pos_integer,
    :neg_integer,
    :byte,
    :char,
    :arity,
    :range
  ]

  # Stands for unknown parts of a type until the value is known which it describes.
  @unknown %{unknown: []}

  @doc """
  The result of a function according to its spec.

  `unknown` is the value used for types which could be anything, and if there is no spec.
  """
  @spec result(Beam.t(), Ineffective.Core.id(), Value.t()) :: Value.t()
  def result(beam, id, unknown) do
    {_params, result} = shapes(beam, id)
    fill(result, unknown)
  end

  @doc "Describes unknown parts of the arguments of a function by the types of its parameters."
  @spec refine_arguments(Beam.t(), Ineffective.Core.id(), [Value.t()]) :: [Value.t()]
  def refine_arguments(beam, id, args) do
    case shapes(beam, id) do
      {[], _result} -> args
      {params, _result} -> Enum.zip_with(args, params, &refine/2)
    end
  end

  @doc "Describes unknown parts of the result of a function by its type."
  @spec refine_result(Beam.t(), Ineffective.Core.id(), Value.t()) :: Value.t()
  def refine_result(beam, id, value) do
    {_params, result} = shapes(beam, id)
    refine(value, result)
  end

  ## Refining values

  defp refine(value, shape) when shape == @unknown, do: value

  defp refine(value, shape) do
    value
    |> Enum.map(fn {key, payload} -> refine_alternative(key, payload, shape) end)
    |> Value.join()
  end

  defp refine_alternative(:opaque, capabilities, shape),
    do: fill(shape, Value.opaque(capabilities))

  defp refine_alternative({:tuple, size, _} = key, elements, shape) do
    case for {{:tuple, ^size, _}, shapes} <- shape, do: shapes do
      [shapes] when not is_map_key(shape, :unknown) ->
        %{key => Enum.zip_with(elements, shapes, &refine/2)}

      _ ->
        %{key => elements}
    end
  end

  defp refine_alternative(:list, list, %{list: {:many, element, _}} = shape)
       when not is_map_key(shape, :unknown) do
    {list, _} = Value.map_payload(:list, list, nil, &{refine(&1, element), &2})
    %{list: list}
  end

  defp refine_alternative(key, payload, _shape), do: %{key => payload}

  # Puts `unknown` in place of the parts of a shape which could be anything.
  defp fill(shape, unknown) do
    shape
    |> Enum.map(fn
      {:unknown, []} ->
        unknown

      {{:kind, :atom}, []} ->
        atom(unknown)

      {key, payload} ->
        {payload, _} = Value.map_payload(key, payload, nil, &{fill(&1, unknown), &2})
        %{key => payload}
    end)
    |> Value.join()
  end

  # The names of known modules are better than any atom.
  defp atom(%{opaque: capabilities} = unknown) do
    if :dynamic in capabilities or :atom in capabilities,
      do: Value.kind(:atom),
      else: unknown
  end

  defp atom(_unknown), do: Value.kind(:atom)

  ## Shapes

  # The parameters and the result of a function, as values with parts that are `@unknown`.
  defp shapes(beam, id) do
    Beam.memoize(beam, {:shapes, id}, fn ->
      case specs(beam, id) do
        [] ->
          {[], @unknown}

        specs ->
          {params, results} = specs |> Enum.map(&shape(beam, id, &1)) |> Enum.unzip()
          {Enum.zip_with(params, &Value.join/1), Value.join(results)}
      end
    end)
  end

  defp specs(beam, {module, name, arity}) do
    for {:attribute, _, :spec, {{^name, ^arity}, specs}} <- Beam.forms(beam, module),
        spec <- specs,
        do: spec
  end

  defp types(beam, module) do
    Beam.memoize(beam, {:types, module}, fn ->
      for {:attribute, _, kind, {name, type, params}}
          when kind in [:type, :typep, :opaque, :nominal] <- Beam.forms(beam, module),
          into: %{},
          do: {{name, length(params)}, type}
    end)
  end

  defp shape(beam, id, {:type, _, :bounded_fun, [fun, constraints]}) do
    vars =
      for {:type, _, :constraint, [{:atom, _, :is_subtype}, [{:var, _, name}, type]]} <-
            constraints,
          into: %{},
          do: {name, type}

    shape(beam, id, fun, vars)
  end

  defp shape(beam, id, fun), do: shape(beam, id, fun, %{})

  defp shape(beam, {module, _, _}, {:type, _, :fun, [params, result]}, vars) do
    env = %{beam: beam, module: module, vars: vars}
    {:type, _, :product, params} = params
    {Enum.map(params, &value(&1, env, @max_type_depth)), value(result, env, @max_type_depth)}
  end

  defp value(_type, _env, 0), do: @unknown
  defp value({:atom, _, atom}, _env, _depth), do: Value.atom(atom)
  defp value({:integer, _, _}, _env, _depth), do: Value.kind(:integer)
  defp value({:ann_type, _, [_var, type]}, env, depth), do: value(type, env, depth)

  defp value({:var, _, name}, env, depth) do
    case env.vars do
      %{^name => type} -> value(type, env, depth - 1)
      %{} -> @unknown
    end
  end

  defp value({:user_type, _, name, args}, env, depth),
    do: named_type(env.module, name, length(args), env, depth)

  defp value({:remote_type, _, [{:atom, _, module}, {:atom, _, name}, args]}, env, depth) do
    if Beam.readable?(env.beam, module),
      do: named_type(module, name, length(args), env, depth),
      else: @unknown
  end

  defp value({:type, _, :union, types}, env, depth),
    do: types |> Enum.map(&value(&1, env, depth)) |> Value.join()

  defp value({:type, _, :tuple, elements}, env, depth) when is_list(elements),
    do: elements |> Enum.map(&value(&1, env, depth - 1)) |> Value.tuple()

  defp value({:type, _, name, [element]}, env, depth) when name in [:list, :nonempty_list],
    do: Value.list(value(element, env, depth - 1))

  defp value({:type, _, :map, fields}, env, depth) when is_list(fields) do
    known =
      for {:type, _, _, [{:atom, _, key}, type]} <- fields, into: %{__struct__: @unknown} do
        {key, value(type, env, depth - 1)}
      end

    Value.map(known, @unknown)
  end

  defp value({:type, _, :map, :any}, _env, _depth),
    do: Value.map(%{__struct__: @unknown}, @unknown)

  defp value({:type, _, name, _args}, _env, _depth) do
    cond do
      name in @integers ->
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
        @unknown
    end
  end

  defp value(_type, _env, _depth), do: @unknown

  defp named_type(module, name, arity, env, depth) do
    case types(env.beam, module) do
      %{{^name, ^arity} => type} ->
        value(type, %{env | module: module, vars: %{}}, depth - 1)

      %{} ->
        @unknown
    end
  end
end
