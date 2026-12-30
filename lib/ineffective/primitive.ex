defmodule Ineffective.Primitive do
  @moduledoc """
  Built-in functions with a precise abstract implementation.

  The functions here pass on parts of their arguments, or call them. For other built-in functions
  the general treatment of `Ineffective.Trusted` functions is sufficient.
  """

  alias Ineffective.{Beam, Call, Effects, Value}

  @pure [
    {:erlang, :++, 2},
    {:erlang, :append, 2},
    {:erlang, :--, 2},
    {:erlang, :subtract, 2},
    {:erlang, :max, 2},
    {:erlang, :min, 2},
    {:erlang, :append_element, 2},
    {:erlang, :delete_element, 2},
    {:erlang, :insert_element, 3},
    {:erlang, :hd, 1},
    {:erlang, :tl, 1},
    {:erlang, :element, 2},
    {:erlang, :setelement, 3},
    {:erlang, :tuple_to_list, 1},
    {:erlang, :map_get, 2},
    {:erlang, :make_fun, 3},
    {:erlang, :get_module_info, 1},
    {:erlang, :get_module_info, 2},
    {:lists, :keysort, 2},
    {:lists, :reverse, 1},
    {:lists, :reverse, 2},
    {:lists, :sort, 1},
    {:lists, :subtract, 2},
    {:lists, :ukeysort, 2},
    {:lists, :usort, 1},
    {:lists, :keyfind, 3},
    {:maps, :find, 2},
    {:maps, :from_keys, 2},
    {:maps, :from_list, 1},
    {:maps, :get, 2},
    {:maps, :iterator, 1},
    {:maps, :keys, 1},
    {:maps, :merge, 2},
    {:maps, :next, 1},
    {:maps, :put, 3},
    {:maps, :remove, 2},
    {:maps, :take, 2},
    {:maps, :to_list, 1},
    {:maps, :update, 3},
    {:maps, :values, 1}
  ]

  @effectful [
    {:erlang, :apply, 2},
    {:erlang, :apply, 3},
    {:erlang, :error, 1},
    {:erlang, :error, 2},
    {:erlang, :error, 3},
    {:erlang, :exit, 1},
    {:erlang, :raise, 3},
    {:erlang, :throw, 1},
    {:lists, :sort, 2},
    {:lists, :usort, 2},
    {:maps, :fold, 3},
    {:maps, :iterator, 2},
    {Enum, :sort, 1},
    {Enum, :sort, 2},
    {Supervisor, :init_child, 1},
    {Supervisor, :child_spec, 2},
    {Kernel, :struct, 2},
    {Kernel, :struct!, 2},
    # Reads a field written as `x.y`, for which `x` may also be a module.
    {:elixir_erl_pass, :no_parens_remote, 2}
  ]

  @child_fields [:id, :start, :restart, :shutdown, :type, :modules, :significant]
  @orders [{:atom, :asc}, {:atom, :desc}]

  @primitives MapSet.new(@pure ++ @effectful)

  def primitive?(id), do: id in @primitives

  @spec call(Call.t(), Ineffective.Core.id(), [Value.t()]) :: Call.outcome()
  def call(state, {module, name, _}, args) when {module, name, length(args)} in @pure,
    do: {Effects.none(), pure(module, name, args), state}

  def call(state, {:erlang, :apply, 3}, args), do: Call.run(state, :apply_mfa, args)

  def call(state, {:erlang, :apply, 2}, [fun, args]) do
    # The arity is taken from the list if it is known, and from the function otherwise.
    Enum.reduce(args, {Effects.none(), Value.none(), state}, fn alternative,
                                                                {effects, value, state} ->
      {more_effects, more_value, state} = apply_list(state, fun, alternative)
      {Effects.join(effects, more_effects), Value.join(value, more_value), state}
    end)
  end

  def call(state, {:erlang, :error, _} = id, [reason | _]),
    do: failure(state, id, raised(Value.atom(:error), reason))

  def call(state, {:erlang, :exit, 1} = id, _args), do: failure(state, id, [:exit])
  def call(state, {:erlang, :throw, 1} = id, _args), do: failure(state, id, [:throw])

  def call(state, {:erlang, :raise, 3} = id, [class, reason, _stacktrace]),
    do: failure(state, id, raised(class, reason))

  def call(state, {:lists, name, 2}, [compare, list]) when name in [:sort, :usort] do
    element = Value.elements(list)
    {effects, _value, state} = Call.run(state, :apply, [compare, element, element])
    {effects, pure(:lists, name, [list]), state}
  end

  # Its own merge sort for whatever is not a list is too complex to keep track of the elements.
  def call(state, {Enum, :sort, _}, [enumerable | sorter]) do
    {effects, list, state} = Call.invoke(state, {Enum, :to_list, 1}, [enumerable])
    element = Value.elements(list)

    # A function, a module, or `{:asc | :desc, module}`.
    sorter = Value.join(sorter)
    module = sorter |> Value.join(Value.project(sorter, {:elem, 1})) |> Map.drop(@orders)

    {function_effects, _value, state} = Call.run(state, :apply, [sorter, element, element])

    {module_effects, _value, state} =
      Call.run(state, {:remote, :compare}, [module, element, element])

    effects = effects |> Effects.join(function_effects) |> Effects.join(module_effects)
    {effects, some(list), state}
  end

  # The order is an atom, or a function comparing two keys.
  def call(state, {:maps, :iterator, 2}, [map, order]) do
    key = Value.elements(pure(:maps, :keys, [map]))
    compare = Map.reject(order, &match?({{:atom, _}, _}, &1))
    {effects, _value, state} = Call.run(state, :apply, [compare, key, key])
    {effects, pure(:maps, :iterator, [map]), state}
  end

  # Its loop over an iterator is too complex to keep track of the accumulator. `Enum.reduce/3` calls
  # this for maps, so its result would be unknown even for lists.
  def call(state, {:maps, :fold, 3}, [fun, acc, map]) do
    pair = [map, pure(:maps, :to_list, [map])] |> Value.join() |> Value.elements()
    [key, value] = for index <- 0..1, do: Value.project(pair, {:elem, index})

    Call.fold(state, acc, &Call.run(&2, :apply, [fun, key, value, &1]))
  end

  # Private, and used wherever Elixir accepts a child of a supervisor: a module, a module with an
  # argument, or a specification. It calls itself for a module, which would be too complex.
  def call(state, {Supervisor, :init_child, 1}, [child]) do
    [module, arg] = for index <- 0..1, do: Value.project(child, {:elem, index})
    {effects, spec, state} = Call.run(state, {:remote, :child_spec}, [module, arg])

    {more_effects, default, state} =
      Call.run(state, {:remote, :child_spec}, [child, Value.items([])])

    specified =
      Map.reject(child, &(match?({{:atom, _}, _}, &1) or match?({{:tuple, 2, _}, _}, &1)))

    {Effects.join(effects, more_effects), Value.join([spec, default, specified]), state}
  end

  # Folds over the overrides, so that every field could have the value of any other.
  def call(state, {Supervisor, :child_spec, 2} = id, [child, overrides]) do
    {effects, spec, state} = Call.invoke(state, {Supervisor, :init_child, 1}, [child])

    {spec, valid?} =
      Enum.reduce(Value.elements(overrides), {spec, true}, fn override, {spec, valid?} ->
        override = Map.new([override])
        value = Value.project(override, {:elem, 1})

        case Map.keys(Value.project(override, {:elem, 0})) do
          [{:atom, key}] when key in @child_fields ->
            {Value.join(spec, Value.put_key(spec, {:key, key}, value)), valid?}

          _ ->
            {Value.join(spec, Value.put_key(spec, :any, value)), false}
        end
      end)

    invalid = if valid?, do: [], else: [{:raise, ArgumentError}]
    {Effects.join(effects, Call.labels(invalid, id)), spec, state}
  end

  # `module.function` without parentheses is deprecated for modules in variables. It is supported
  # if the module is known, but not reported as unknown otherwise: any access to a field would be.
  def call(state, {:elixir_erl_pass, :no_parens_remote, 2}, [module, name]) do
    modules = Map.filter(module, &(match?({{:atom, _}, _}, &1) and module?(state, &1)))
    {effects, value, state} = Call.run(state, :apply_mfa, [modules, name, Value.items([])])
    {effects, Value.tuple([Value.atom(:ok), value]), state}
  end

  # The implementation in `Kernel` accepts modules and structs, and calls itself with the latter.
  def call(state, {Kernel, _, 2}, [module_or_struct, fields]) do
    {atoms, structs} = Map.split_with(module_or_struct, &match?({{:atom, _}, _}, &1))
    {effects, new, state} = Call.run(state, {:remote, :__struct__}, [atoms])
    {unknown_effects, unknown, state} = unknown_struct(state, structs)

    value =
      [new, unknown, structs]
      |> Value.join()
      |> Value.put_key(:any, Value.join(Value.elements(fields), Value.project(fields, :any)))

    {Effects.join(effects, unknown_effects), value, state}
  end

  defp unknown_struct(state, value),
    do: Call.run(state, {:remote, :__struct__}, [Map.reject(value, &match?({:map, _}, &1))])

  defp module?(state, {{:atom, atom}, _}), do: Beam.exists?(state.beam, atom)

  defp failure(state, id, labels), do: {Call.labels(labels, id), Value.none(), state}

  @doc """
  The labels for raising an exception with a class and reason.

  Raising a caught exception again has the label `{:rethrow, name}`, see `Ineffective.Eval`.
  """
  # Without a value, the arguments never return.
  def raised(class, reason) when class == %{} or reason == %{}, do: []

  def raised(class, reason) do
    classes = Map.keys(class)

    case for {{:caught, name, atom}, _} <- reason, classes == [{:atom, atom}], do: name do
      [] ->
        classes |> Enum.flat_map(&exception(&1, reason)) |> Enum.uniq()

      names ->
        # A caught exception is also `:opaque`, but anything else was not caught here.
        others =
          Map.reject(reason, fn {key, _} -> key == :opaque or match?({:caught, _, _}, key) end)

        Enum.map(names, &{:rethrow, &1}) ++ Enum.flat_map(classes, &exception(&1, others))
    end
  end

  defp exception({:atom, :error}, reason),
    do: reason |> Enum.flat_map(&exception_types/1) |> Enum.uniq()

  defp exception({:atom, class}, reason) when class in [:throw, :exit],
    do: if(reason == %{}, do: [], else: [class])

  defp exception({:atom, _other}, _reason), do: []
  defp exception(_unknown, _reason), do: Effects.exceptions()

  defp exception_types({:map, {%{__struct__: struct}, _}}) when struct != %{} do
    for key <- Map.keys(struct) do
      case key do
        {:atom, module} when module != nil -> {:raise, module}
        _ -> :raise
      end
    end
  end

  defp exception_types(_alternative), do: [:raise]

  defp apply_list(state, fun, {:list, {:items, items}}),
    do: Call.run(state, :apply, [fun | items])

  defp apply_list(state, fun, {key, payload}) do
    list = %{key => payload}

    if Enum.all?(fun, &match?({{:fun, _}, _}, &1)) do
      Enum.reduce(fun, {Effects.none(), Value.none(), state}, fn {{:fun, id} = key, captured},
                                                                 {effects, value, state} ->
        args = List.duplicate(Value.elements(list), elem(id, 2) - length(captured))
        {more_effects, more_value, state} = Call.run(state, :apply, [%{key => captured} | args])
        {Effects.join(effects, more_effects), Value.join(value, more_value), state}
      end)
    else
      # Neither is known. Whatever is called can only use what it is given.
      Call.run(state, :apply, [Value.widen(fun), list])
    end
  end

  ## Functions without effects

  defp pure(:erlang, name, [left, right]) when name in [:++, :append], do: append(left, right)

  defp pure(module, name, [left, _right])
       when module in [:erlang, :lists] and name in [:--, :subtract],
       do: some(left)

  defp pure(:erlang, name, args) when name in [:max, :min], do: Value.join(args)

  defp pure(:erlang, :append_element, [tuple, new]),
    do: map_tuple(tuple, new, &Value.tuple(&1 ++ [new]))

  defp pure(:erlang, :delete_element, [_index, tuple]) do
    map_tuple(tuple, Value.none(), fn elements ->
      Value.tuple(List.duplicate(Value.join(elements), max(length(elements) - 1, 0)))
    end)
  end

  defp pure(:erlang, :insert_element, [_index, tuple, new]) do
    map_tuple(tuple, new, fn elements ->
      Value.tuple(List.duplicate(Value.join([new | elements]), length(elements) + 1))
    end)
  end

  defp pure(:erlang, :hd, [list]), do: Value.project(list, :head)
  defp pure(:erlang, :tl, [list]), do: Value.project(list, :tail)
  defp pure(:erlang, :element, [_index, tuple]), do: Value.project(tuple, :any)

  defp pure(:erlang, :setelement, [_index, tuple, new]) do
    map_tuple(tuple, new, fn elements ->
      elements |> Enum.map(&Value.join(&1, new)) |> Value.tuple()
    end)
  end

  defp pure(:erlang, :tuple_to_list, [tuple]) do
    Enum.reduce(tuple, Value.none(), fn
      {{:tuple, _, _}, elements}, acc -> Value.join(Value.items(elements), acc)
      {key, payload}, acc -> Value.join(Value.list(Value.project(%{key => payload}, :any)), acc)
    end)
  end

  defp pure(:erlang, :make_fun, [module, name, _arity]) do
    # Only written as `&module.name/arity` with a variable, or in Erlang.
    if module == Value.none() or name == Value.none(),
      do: Value.none(),
      else: Value.opaque([:dynamic])
  end

  defp pure(:erlang, :get_module_info, _args), do: Value.opaque([:dynamic])

  defp pure(:erlang, :map_get, [key, map]), do: get(map, key)
  defp pure(:lists, :reverse, [list]), do: reverse(list)
  defp pure(:lists, name, [list]) when name in [:sort, :usort], do: some(list)
  defp pure(:lists, name, [_index, list]) when name in [:keysort, :ukeysort], do: some(list)

  defp pure(:maps, :from_keys, [keys, value]),
    do: Value.map(%{}, Value.join(Value.elements(keys), value))

  defp pure(:lists, :reverse, [list, tail]), do: list |> reverse() |> append(tail)

  defp pure(:lists, :keyfind, [_key, _index, list]),
    do: Value.join(Value.elements(list), Value.atom(false))

  defp pure(:maps, :get, [key, map]), do: get(map, key)

  defp pure(:maps, :find, [key, map]),
    do: Value.join(Value.tuple([Value.atom(:ok), get(map, key)]), Value.atom(:error))

  defp pure(:maps, :put, [key, value, map]) do
    selector = selector(key)
    value = if selector == :any, do: Value.join(key, value), else: value
    Value.put_key(map, selector, value)
  end

  defp pure(:maps, :update, args), do: pure(:maps, :put, args)

  # Fields may be absent, so those of the second map do not replace those of the first one.
  defp pure(:maps, :merge, [left, right]) do
    case {left, right} do
      {%{map: {fields1, other1}}, %{map: {fields2, other2}}}
      when map_size(left) == 1 and map_size(right) == 1 ->
        fields =
          Map.merge(fields1, fields2, fn _key, value1, value2 -> Value.join(value1, value2) end)

        fields =
          Map.new(fields, fn {key, value} -> {key, join_other(key, value, [other1, other2])} end)

        Value.map(fields, Value.join(other1, other2))

      _ ->
        Value.join(
          Value.put_key(left, :any, Value.project(right, :any)),
          Value.put_key(right, :any, Value.project(left, :any))
        )
    end
  end

  defp pure(:maps, :remove, [_key, map]), do: map

  defp pure(:maps, :take, [key, map]),
    do: Value.join(Value.tuple([get(map, key), map]), Value.atom(:error))

  defp pure(:maps, :keys, [map]), do: Value.list(keys(map))
  defp pure(:maps, :values, [map]), do: Value.list(values(map))
  defp pure(:maps, :to_list, [map]), do: Value.list(Value.tuple([keys(map), values(map)]))

  # An iterator is represented by the list of its pairs.
  defp pure(:maps, :iterator, [map]), do: pure(:maps, :to_list, [map])

  defp pure(:maps, :next, [iterator]) do
    pair = Value.elements(iterator)
    [key, value] = for index <- 0..1, do: Value.project(pair, {:elem, index})
    Value.join(Value.tuple([key, value, iterator]), Value.atom(:none))
  end

  defp pure(:maps, :from_list, [list]) do
    pair = Value.elements(list)
    [key, value] = for index <- 0..1, do: Value.project(pair, {:elem, index})
    Value.map(%{}, Value.join(key, value))
  end

  # Any elements of a list in any order.
  defp some(list), do: if(list == Value.none(), do: list, else: Value.list(Value.elements(list)))

  # `fun` returns a new tuple for given elements. If these are unknown, everything is merged.
  defp map_tuple(tuple, new, fun) do
    Enum.reduce(tuple, Value.none(), fn
      {{:tuple, _, _}, elements}, acc ->
        Value.join(fun.(elements), acc)

      alternative, acc ->
        [Map.new([alternative]), new]
        |> Enum.map(&Value.widen/1)
        |> Value.join()
        |> Value.join(acc)
    end)
  end

  defp append(left, right) do
    case left do
      %{list: {:items, items}} when map_size(left) == 1 -> List.foldr(items, right, &Value.cons/2)
      %{} -> Value.join(right, Value.cons(Value.elements(left), right))
    end
  end

  defp reverse(%{list: {:items, items}} = list) when map_size(list) == 1,
    do: Value.items(Enum.reverse(items))

  defp reverse(list), do: Value.list(Value.elements(list))

  defp get(map, key), do: Value.project(map, selector(key))

  @doc "The selector for a key which is an abstract value."
  def selector(key) do
    case Map.keys(key) do
      [{:atom, atom}] -> {:key, atom}
      _ -> :any
    end
  end

  defp join_other(:__struct__, value, _others), do: value
  defp join_other(_key, value, others), do: Value.join([value | others])

  defp keys(map) do
    Enum.reduce(map, Value.none(), fn
      {:map, {fields, other}}, acc ->
        fields
        |> Map.keys()
        |> Enum.map(&Value.from_term/1)
        |> Value.join()
        |> Value.join(other)
        |> Value.join(acc)

      {key, payload}, acc ->
        Value.join(Value.project(%{key => payload}, :any), acc)
    end)
  end

  defp values(map) do
    Enum.reduce(map, Value.none(), fn
      {:map, {fields, other}}, acc ->
        fields |> Map.values() |> Value.join() |> Value.join(other) |> Value.join(acc)

      {key, payload}, acc ->
        Value.join(Value.project(%{key => payload}, :any), acc)
    end)
  end
end
