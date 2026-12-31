defmodule Ineffective.Guard do
  @moduledoc """
  Decides whether a guard holds for abstract values.

  Guards tell which clause is taken, and with it which code is called. They are also how `rescue`
  selects exceptions. Only type checks, comparisons of atoms, access to fields and boolean operators
  are understood. Everything else may or may not hold.
  """

  alias Ineffective.Value

  @type outcome :: :yes | :no | :maybe

  @type_checks %{
    is_atom: [:atom],
    is_binary: [:bitstring],
    is_bitstring: [:bitstring],
    is_boolean: [:atom],
    is_float: [:float],
    is_function: [:fun],
    is_integer: [:integer],
    is_list: [:list],
    is_map: [:map],
    is_number: [:integer, :float],
    is_pid: [:pid],
    is_port: [:port],
    is_reference: [:reference],
    is_tuple: [:tuple]
  }

  # These hold only for some values of a type.
  @partial_checks [:is_binary, :is_boolean]

  @doc "Whether a guard holds for all, none or some of the values in `env`."
  @spec check(tuple | atom, %{term => Value.t()}) :: outcome
  def check(guard, env) do
    case eval(guard, env) do
      {%{{:atom, true} => _} = value, false} when map_size(value) == 1 -> :yes
      {%{{:atom, true} => _}, _fails?} -> :maybe
      {value, _fails?} -> if boolean?(value), do: :no, else: :maybe
    end
  end

  @doc """
  Limits the values in `env` to those for which a guard may hold.

  Only type checks combined by `and` are understood.
  """
  @spec narrow(tuple | atom, %{term => Value.t()}) :: %{term => Value.t()}
  def narrow({:call, _site, {:value, module}, {:value, name}, args}, env) do
    case {Map.keys(module), Map.keys(name), args} do
      {[{:atom, :erlang}], [{:atom, check}], [{:var, variable}]}
      when is_map_key(@type_checks, check) and is_map_key(env, variable) ->
        Map.update!(env, variable, &of_types(&1, @type_checks[check]))

      {[{:atom, :erlang}], [{:atom, :and}], [left, right]} ->
        narrow(right, narrow(left, env))

      _ ->
        env
    end
  end

  # `left and right`
  def narrow({:case, left, [_, _ | _] = clauses}, env) do
    with {_, {:value, _}, {:value, no}} when no == %{{:atom, false} => []} <-
           Enum.find(clauses, &selected?(&1, false)),
         {_, {:value, _}, right} <- Enum.find(clauses, &selected?(&1, true)) do
      narrow(right, narrow(left, env))
    else
      _ -> env
    end
  end

  # `(guard) =:= true`
  def narrow(
        {:let, [name], guard, {:call, _, _, {:value, same}, [{:var, name}, {:value, yes}]}},
        env
      )
      when is_map_key(same, {:atom, :"=:="}) and yes == %{{:atom, true} => []},
      do: narrow(guard, env)

  def narrow({:try, guard, [name], {:var, name}, _names, {:value, _}}, env),
    do: narrow(guard, env)

  def narrow(_guard, env), do: env

  @doc """
  Limits the values matched by variables to those for which a guard does not hold.

  Only a single type check is understood.
  """
  @spec exclude(tuple | atom, [term], [Value.t()]) :: [Value.t()]
  def exclude({:call, _, {:value, module}, {:value, name}, [{:var, variable}]}, patterns, values) do
    with [{:atom, :erlang}] <- Map.keys(module),
         [{:atom, check}] when check not in @partial_checks <- Map.keys(name),
         %{^check => types} <- @type_checks do
      Enum.zip_with(patterns, values, fn
        {:var, ^variable}, value -> without_types(value, types)
        _pattern, value -> value
      end)
    else
      _ -> values
    end
  end

  def exclude(_guard, _patterns, values), do: values

  defp without_types(value, [type]) when type in [:list, :map, :tuple],
    do: Value.project(value, {:not_type, type})

  defp without_types(value, types),
    do: Map.reject(value, fn {key, _} -> Value.type(key) in types end)

  # Values of unknown type have parts that depend on it, or none at all.
  defp of_types(value, types) do
    value
    |> Enum.map(fn {key, payload} ->
      case {Value.type(key), key, types} do
        {:unknown, {name, _, _}, _} when name != :sym ->
          %{key => payload}

        {:unknown, _, [type]} when type in [:list, :map, :tuple] ->
          Value.project(%{key => payload}, {:type, type})

        {:unknown, _, types} when types not in [[:atom], [:fun]] ->
          Value.join(Enum.map(types, &Value.kind/1))

        {type, _, _} ->
          if type == :unknown or type in types, do: %{key => payload}, else: Value.none()
      end
    end)
    |> Value.join()
  end

  # Returns the value, and whether the evaluation may fail. If it always does, there is no value.
  defp eval({:value, value}, _env), do: {value, false}

  # The marker of a caught exception says nothing about its value.
  defp eval({:var, name}, env) do
    case env do
      %{^name => value} when is_map(value) and value != %{} ->
        case Map.reject(value, &match?({{:caught, _, _}, _}, &1)) do
          known when known == %{} -> unknown()
          known -> {known, false}
        end

      %{} ->
        unknown()
    end
  end

  defp eval({:let, [name], expr, body}, env) do
    {value, fails?} = eval(expr, env)

    if value == %{} do
      {value, true}
    else
      {result, body_fails?} = eval(body, Map.put(env, name, value))
      {result, fails? or body_fails?}
    end
  end

  defp eval({:call, _site, {:value, module}, {:value, name}, args}, env) do
    {args, fails} = args |> Enum.map(&eval(&1, env)) |> Enum.unzip()

    with [{:atom, :erlang}] <- Map.keys(module),
         [{:atom, name}] <- Map.keys(name),
         true <- Enum.all?(args, &(&1 != Value.none())) do
      {value, fails?} = call(name, args)
      {value, fails? or Enum.any?(fails)}
    else
      # An argument always fails.
      false -> {Value.none(), true}
      _ -> unknown()
    end
  end

  # `and` and `or` select between `true` and `false`.
  defp eval({:case, expr, clauses}, env) do
    {subject, fails?} = eval(expr, env)

    if boolean?(subject) do
      results =
        for {:atom, boolean} <- Map.keys(subject),
            do: clauses |> Enum.find(&selected?(&1, boolean)) |> branch(env)

      {values, branch_fails} = Enum.unzip(results)
      {Value.join(values), fails? or Enum.any?(branch_fails)}
    else
      unknown()
    end
  end

  # The compiler puts guards that may fail into `try guard of x -> x catch _ -> false`.
  defp eval({:try, expr, [name], {:var, name}, _names, {:value, handled}}, env) do
    {value, fails?} = eval(expr, env)
    {if(fails?, do: Value.join(value, handled), else: value), false}
  end

  defp eval(_other, _env), do: unknown()

  defp selected?({[{:const, atom}], _guard, _body}, boolean), do: atom == boolean
  defp selected?({[{:var, _}], _guard, _body}, _boolean), do: true
  defp selected?(_clause, _boolean), do: false

  defp branch({_patterns, {:value, _}, body}, env), do: eval(body, env)
  defp branch(_clause, _env), do: unknown()

  defp unknown, do: {Value.opaque(), true}

  defp boolean?(value),
    do: Enum.all?(Map.keys(value), &(&1 in [{:atom, true}, {:atom, false}]))

  ## Built-in functions

  defp call(check, [value]) when is_map_key(@type_checks, check) do
    types = Map.fetch!(@type_checks, check)

    results =
      for key <- Map.keys(value) do
        type = Value.type(key)

        cond do
          not Enum.any?(types, &Value.possible_type?(key, &1)) -> Value.atom(false)
          type == :unknown or (type in types and check in @partial_checks) -> Value.boolean()
          type in types -> Value.atom(true)
          true -> Value.atom(false)
        end
      end

    {Value.join(results), false}
  end

  defp call(name, [left, right]) when name in [:==, :"=:="], do: {equal(left, right), false}

  defp call(name, [left, right]) when name in [:"/=", :"=/="],
    do: {negate(equal(left, right)), false}

  defp call(:not, [value]),
    do: if(boolean?(value), do: {negate(value), false}, else: unknown())

  defp call(name, [left, right]) when name in [:and, :or] do
    if boolean?(left) and boolean?(right) do
      results =
        for {:atom, left} <- Map.keys(left), {:atom, right} <- Map.keys(right) do
          Value.atom(if name == :and, do: left and right, else: left or right)
        end

      {Value.join(results), false}
    else
      unknown()
    end
  end

  defp call(:map_get, [key, map]) do
    case Map.keys(key) do
      [{:atom, name}] ->
        value = Value.project(map, {:key, name})
        {value, not struct_field?(map, name)}

      _ ->
        unknown()
    end
  end

  defp call(:is_map_key, [key, map]) do
    with [{:atom, name}] <- Map.keys(key), true <- struct_field?(map, name) do
      {Value.atom(true), false}
    else
      _ -> {Value.boolean(), true}
    end
  end

  defp call(:tuple_size, [value]) do
    types = value |> Map.keys() |> Enum.map(&Value.type/1)

    if Enum.any?(types, &(&1 in [:tuple, :unknown])),
      do: {Value.kind(:integer), true},
      else: {Value.none(), true}
  end

  defp call(_name, _args), do: unknown()

  # Fields may be missing in some of the maps a value stands for. This is only certain for those that
  # every exception and struct has.
  defp struct_field?(%{map: {%{__struct__: struct} = fields, _}} = value, name)
       when map_size(value) == 1 and map_size(struct) == 1 do
    match?([{:atom, module}] when module != nil, Map.keys(struct)) and
      name in [:__struct__, :__exception__] and is_map_key(fields, name)
  end

  defp struct_field?(_value, _name), do: false

  defp equal(left, right) do
    case {Map.keys(left), Map.keys(right)} do
      {[{:atom, atom}], [{:atom, atom}]} ->
        Value.atom(true)

      {left, right} ->
        # Other types are not compared, as `1 == 1.0`.
        cond do
          not (Enum.all?(left, &atom?/1) or Enum.all?(right, &atom?/1)) -> Value.boolean()
          Enum.any?(left, &(&1 in right or not known?(&1))) -> Value.boolean()
          Enum.any?(right, &(not known?(&1))) -> Value.boolean()
          true -> Value.atom(false)
        end
    end
  end

  defp atom?(key), do: match?({:atom, _}, key)
  # Whether it is certain which atom it is, if any.
  defp known?(key), do: atom?(key) or Value.type(key) not in [:atom, :unknown]

  defp negate(value) do
    Map.new(value, fn {{:atom, boolean}, payload} -> {{:atom, not boolean}, payload} end)
  end
end
