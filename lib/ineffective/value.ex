defmodule Ineffective.Value do
  @moduledoc """
  Abstract values: what is known at compile time about a runtime value.

  Effects of dynamic calls depend on values, so inference tracks the parts of them that can
  influence a call: functions, atoms (which may name modules) and the structures holding them.

  A value is a map of *alternatives*, and the empty map is "no value" (the expression never
  returns). Each alternative has a key and a payload. Joining two values merges the payloads of
  equal keys, so a value holds at most one list, one closure per `fn`, and so on. Tuples are told
  apart by their size and their first element if it is an atom, as in `{:ok, _}` and `{:error, _}`.

      {:atom, atom}            => []                     or `[value]`, see `mark_modules/2`
      {:kind, kind}            => []                     any value of a primitive kind
      {:kind, :atom}           => [none]                 an atom which was made here, see `made_atom/0`
      {:kind, :data}           => []                     anything without functions, see
                                                         `Ineffective.Call`
      {:tuple, size, tag}      => [value]                the tag is `{:atom, atom}` or `:none`
      :list                    => {:items, [value]}      a proper list of known length
                                | {:many, element, improper_tail}
      :map                     => {%{key => value}, other}
      {:fun, id}               => [captured value]
      :opaque                  => MapSet of capabilities
      {:caught, name, class}   => []                     an exception, or a part of it
      {:sym, root, path}       => [value]                see below
      {:rec, key, path}        => []                     see below

  ## Symbolic values

  A function is analysed once, for all possible arguments. Its parameters are symbols, and so is
  everything derived from them. `{:sym, {:param, 0}, [:head]}` is an element of the list given as
  first argument. `{:sym, {:result, op, head}, path}` is the result of a call that cannot be
  resolved yet, because it depends on the symbol `head`; its payload are the other arguments.

  ## Recursive values

  Folds produce values which contain themselves: the accumulator passed to a callback may be the
  result of that callback. `{:rec, key, path}` refers back to the enclosing alternative with that
  key, which keeps such values finite without losing precision.

  ## Capabilities

  When a value gets too large it is widened to an *opaque* one. This forgets its structure, but
  not which functions can be reached through it. These are its capabilities:

      {:fun, id}      a function
      {:module, name} a module
      {:struct, name} a struct, whose protocol implementations may be called
      :atom           an unknown atom, which may name any module
      :struct         the name of an unknown struct
      {:param, index} whatever can be reached through a parameter
      {:returned, index, op}  whatever `op` returns if it calls a module reached through a parameter,
                      such as `{:remote, name, arity}`, or a function for `:apply`. This is `:any` for
                      several calls
      :dynamic        anything found in a message or in state, or data
      :function       a function which got here in another way, but is not known
      :results        whatever the functions among the capabilities return
      {:mfa, module, name, count}  a module, a name and at least `count` arguments, see below
      :named          the same, but either the module or the name is not known
      {:calls, call}  not part of a value, but tells what is done with it: modules among the other
                      capabilities are called by `{:remote, name, arity}`, `:apply_mfa` or
                      `{:apply_name, module}`

  Code cannot call a function it has no access to. Calling an opaque value can thus only have the
  effects of its capabilities and those of the arguments, which makes widening safe.

  ## Functions given by name

  A function is often given as `{module, name, args}`, such as in the specification of a child of a
  supervisor. So wherever these three are next to each other in a tuple or list, they are a
  capability. The first two are `{:atom, atom}`, `{:param, 0}` for anything in that parameter,
  `:made` for an unknown atom that was made of text, or `:unknown`. The number of arguments is `:any`
  if they may not even be a list, and `:separate` if the module and the name are not next to each
  other. More arguments may be added by whoever calls it.

  A module next to a name is one as well if both are known, here or by a caller. So are two fields of
  a map or keywords.
  """

  @type t :: map
  @type selector ::
          {:elem, non_neg_integer}
          | {:elem, non_neg_integer, size :: pos_integer, tag :: {:atom, atom} | :none}
          | {:key, term}
          | :head
          | :tail
          | :any
          | :deep
          | {:type | :not_type, :list | :map | :tuple}
          | {:tag, atom}
  @type capability ::
          {:fun, Ineffective.Core.id()}
          | {:module, module}
          | {:struct, module}
          | {:param, non_neg_integer}
          | {:returned, non_neg_integer, atom | tuple}
          | :atom
          | :struct
          | :dynamic
          | :function
          | :results
          | {:mfa, mfa_part, mfa_part, count}
          | :named
  @type count :: non_neg_integer | :any | :separate
  @type mfa_part :: {:atom, atom} | {:param, non_neg_integer} | :made | :unknown

  # Limits for `normalize/1`. They bound the domain, and with it inference time. Raising them
  # improves precision; no value affects soundness.
  @max_depth 5
  @max_argument_depth 2
  @max_size 80
  @min_share 10
  @max_atoms 24
  @max_tuples 12
  @max_symbols 12
  @max_path 4
  @max_repeated 2
  @max_items 12
  @max_fields 48

  # How many functions three values can give by name. With more of them, they count as not known.
  @max_combinations 12

  ## Construction

  def none, do: %{}
  def atom(atom) when is_atom(atom), do: %{{:atom, atom} => []}
  def boolean, do: %{{:atom, true} => [], {:atom, false} => []}
  def kind(kind), do: %{{:kind, kind} => []}

  @doc """
  An atom which is made of text.

  Next to the name of a function and its arguments, it is the name of a module. Other unknown atoms
  are mostly something else, such as the name of a node or a process.
  """
  def made_atom, do: %{{:kind, :atom} => [none()]}

  def tuple(elements) do
    tag =
      case elements do
        [first | _] when map_size(first) == 1 and not is_map_key(first, :opaque) ->
          with {:atom, _} = atom <- hd(Map.keys(first)), do: atom, else: (_ -> :none)

        _ ->
          :none
      end

    %{{:tuple, length(elements), tag} => elements}
  end

  def items(elements), do: %{list: {:items, elements}}
  def list(element), do: %{list: {:many, element, none()}}
  def map(fields, other \\ %{}), do: %{map: {fields, other}}
  def fun(id, captured \\ []), do: collapse({:fun, id}, captured)
  def param(index), do: symbol({:param, index})
  def symbol(root), do: %{{:sym, root, []} => []}
  def opaque(capabilities \\ []), do: %{opaque: MapSet.new(capabilities)}
  def result(op, head, args), do: collapse({:sym, {:result, op, head}, []}, args)

  @doc "A list cell."
  def cons(head, tail) when tail == %{}, do: if(head == %{}, do: none(), else: items([head]))

  def cons(head, tail) do
    {lists, rest} = Map.split(tail, [:list])

    list =
      case lists do
        %{list: {:items, items}} when length(items) < @max_items ->
          items([head | items])

        %{list: {:items, items}} ->
          list(join([head | items]))

        %{list: {:many, element, improper}} ->
          %{list: {:many, join(head, element), improper}}

        %{} ->
          none()
      end

    if rest == %{},
      do: list,
      else: join(list, %{list: {:many, join(head, elements(rest)), rest}})
  end

  @doc "The abstract value of a literal."
  def from_term(term) when is_atom(term), do: atom(term)
  def from_term(term) when is_integer(term), do: kind(:integer)
  def from_term(term) when is_float(term), do: kind(:float)
  def from_term(term) when is_bitstring(term), do: kind(:bitstring)
  def from_term([]), do: items([])

  def from_term([head | tail]) do
    cons(from_term(head), from_term(tail))
  end

  def from_term(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&from_term/1) |> tuple()

  def from_term(term) when is_map(term),
    do: map(:maps.map(fn _key, value -> from_term(value) end, term))

  def from_term(term) when is_function(term) do
    {:module, module} = Function.info(term, :module)
    {:name, name} = Function.info(term, :name)
    {:arity, arity} = Function.info(term, :arity)
    fun({module, name, arity})
  end

  # Other terms cannot be written as literals, except for references in OTP 28+ and later.
  def from_term(_term), do: opaque()

  @doc """
  Marks atoms which are names of modules, so that they are not forgotten by widening.

  This is only needed for names such as `:ets`. Aliases can be recognized.
  """
  def mark_modules(value, module?) do
    Map.new(value, fn
      {{:atom, atom}, _} = alternative ->
        if module?.(atom), do: {{:atom, atom}, [opaque([{:module, atom}])]}, else: alternative

      {key, payload} ->
        {payload, _} = map_payload(key, payload, nil, &{mark_modules(&1, module?), &2})
        {key, payload}
    end)
  end

  @doc "Whether an atom is written like `Some.Module`."
  def alias?(atom), do: match?("Elixir." <> _, Atom.to_string(atom))

  ## Join

  def join(values), do: Enum.reduce(values, none(), &join/2)

  def join({:values, left}, {:values, right}), do: {:values, zip_join(left, right)}
  def join({:values, _} = values, none) when none == %{}, do: values
  def join(none, {:values, _} = values) when none == %{}, do: values
  def join(left, right) when left == right or right == %{}, do: left
  def join(left, right) when left == %{}, do: right
  def join(left, right), do: Map.merge(left, right, &join_payload/3)

  defp join_payload(:list, {:items, left}, {:items, right}) when length(left) == length(right),
    do: {:items, zip_join(left, right)}

  defp join_payload(:list, left, right) do
    {element1, improper1} = many(left)
    {element2, improper2} = many(right)
    {:many, join(element1, element2), join(improper1, improper2)}
  end

  defp join_payload(:map, {fields1, other1}, {fields2, other2}) do
    fields =
      for key <- Map.keys(Map.merge(fields1, fields2)), into: %{} do
        {key, join(field(fields1, key, other1), field(fields2, key, other2))}
      end

    {fields, join(other1, other2)}
  end

  defp join_payload(:opaque, left, right), do: unite(left, right)

  defp join_payload({kind, _}, left, right) when kind in [:atom, :kind],
    do: if(left == [], do: right, else: left)

  defp join_payload(_key, left, right), do: zip_join(left, right)

  # The type of a struct decides which code is called, so its absence must be remembered.
  defp field(fields, :__struct__, other) when other == %{} do
    case fields do
      %{__struct__: struct} when struct != %{} -> struct
      %{} -> atom(nil)
    end
  end

  defp field(fields, key, other), do: Map.get(fields, key, other)

  defp zip_join(left, right), do: Enum.zip_with(left, right, &join/2)

  defp many({:items, items}), do: {join(items), none()}
  defp many({:many, element, improper}), do: {element, improper}

  ## Projection

  @doc """
  Selects a part of a value.

  `:any` selects all keys and values of a map or all elements of a tuple. Selecting `:tail` gives
  the list itself if its length is unknown. `{:elem, index, size, tag}` is an element of tuples with
  that size, and with that atom as first element unless it is `:none`. `{:type, type}` leaves only
  the alternatives of a type, and `{:not_type, type}` all others. `{:tag, atom}` leaves only tuples
  which may have that atom as first element. Parts that do not exist are no value.
  """
  @spec project(t, selector) :: t
  def project(value, selector),
    do: value |> Enum.map(&project_alternative(&1, selector)) |> join()

  defp project_alternative({{:sym, root, path}, args}, selector) do
    if applicable?(path, selector),
      do: %{{:sym, root, extend(path, selector)} => args},
      else: none()
  end

  defp project_alternative({{:rec, key, path}, []}, selector),
    do: %{{:rec, key, extend(path, selector)} => []}

  # A tuple of unknown size cannot be described any better.
  defp project_alternative({:opaque, capabilities}, {:type, :map}) do
    map(%{__struct__: struct_name(capabilities)}, opaque(capabilities))
  end

  defp project_alternative({:opaque, capabilities}, {:type, :list}),
    do: %{list: {:many, opaque(capabilities), opaque(capabilities)}}

  defp project_alternative({:opaque, capabilities}, {:key, :__struct__}),
    do: struct_name(capabilities)

  defp project_alternative({:opaque, capabilities}, _selector), do: opaque(capabilities)

  defp project_alternative({{:kind, :data}, []}, _selector), do: kind(:data)

  defp project_alternative({key, payload}, {:type, type}),
    do: if(type(key) == type, do: %{key => payload}, else: none())

  defp project_alternative({key, payload}, {:not_type, type}),
    do: if(type(key) == type, do: none(), else: %{key => payload})

  defp project_alternative({{:tuple, _, {:atom, tag}} = key, elements}, {:tag, expected}),
    do: if(tag == expected, do: %{key => elements}, else: none())

  defp project_alternative({{:tuple, size, :none} = key, elements}, {:tag, tag}) do
    first = if size > 0, do: hd(elements), else: none()

    if Enum.any?(first, fn {key, _} -> possible_atom?(key, tag) end),
      do: %{key => elements},
      else: none()
  end

  defp project_alternative({{:tuple, _, _}, elements}, {:elem, index}),
    do: Enum.at(elements, index, none())

  defp project_alternative({{:tuple, size, tag}, elements}, {:elem, index, size, expected})
       when :none in [tag, expected] or tag == expected,
       do: Enum.at(elements, index)

  defp project_alternative({{:tuple, _, _}, elements}, :any), do: join(elements)
  defp project_alternative({:list, {:items, [head | _]}}, :head), do: head
  defp project_alternative({:list, {:items, [_ | tail]}}, :tail), do: items(tail)
  defp project_alternative({:list, {:many, element, _}}, :head), do: element

  defp project_alternative({:list, {:many, _, improper}} = list, :tail),
    do: join(Map.new([list]), improper)

  defp project_alternative({:map, {fields, other}}, {:key, key}), do: Map.get(fields, key, other)

  defp project_alternative({:map, {fields, other}}, :any),
    do:
      Enum.reduce(fields, other, fn {key, value}, acc ->
        from_term(key) |> join(value) |> join(acc)
      end)

  defp project_alternative(_alternative, _selector), do: none()

  defp possible_atom?({:atom, atom}, expected), do: atom == expected
  defp possible_atom?(key, _expected), do: possible_type?(key, :atom)

  # A map with this key is assumed to be a struct, so its name is known to be one.
  defp struct_name(capabilities) do
    if MapSet.member?(capabilities, :dynamic),
      do: capabilities |> MapSet.delete(:dynamic) |> MapSet.put(:struct) |> opaque(),
      else: opaque(capabilities)
  end

  defp applicable?(path, selector) do
    case selector do
      {:type, type} -> possible?(path, type)
      {:not_type, type} -> not match?([{:type, ^type} | _], path)
      {:key, _} -> possible?(path, :map)
      {:tag, tag} -> possible?(path, :tuple) and not other_tag?(path, tag)
      {:elem, _} -> possible?(path, :tuple)
      {:elem, _, _, _} -> possible?(path, :tuple)
      :any -> possible?(path, :map) or possible?(path, :tuple)
      selector when selector in [:head, :tail] -> possible?(path, :list)
      :deep -> true
    end
  end

  defp other_tag?([{:tag, tag} | _], other), do: tag != other
  defp other_tag?(_path, _tag), do: false

  defp possible?([{:type, type} | _], other), do: type == other
  defp possible?([{:tag, _} | _], other), do: other == :tuple
  defp possible?([{:not_type, type} | path], other), do: type != other and possible?(path, other)
  defp possible?(_path, _type), do: true

  # Paths are stored in reverse. Unlike in a concrete list, the elements of a symbolic one are not
  # told apart: in a path, `:head` is any element and `:tail` any remaining list. Functions walking
  # recursive data would select ever deeper parts, so often repeated selectors are replaced by `:deep`.
  # A type is only needed until something else is selected, which determines it just as well.
  defp extend([:deep], _selector), do: [:deep]
  defp extend([{:type, _} | _] = path, {:not_type, _}), do: path
  # This says more than any type. It is still needed to select an element.
  defp extend([{:tag, _} | _] = path, {filter, _}) when filter in [:type, :not_type, :tag],
    do: path

  defp extend(path, {:not_type, _} = selector) do
    {excluded, path} = Enum.split_while(path, &match?({:not_type, _}, &1))
    Enum.uniq(Enum.sort([selector | excluded])) ++ path
  end

  defp extend([{filter, _} | path], selector) when filter in [:type, :not_type],
    do: extend(path, selector)

  defp extend(path, {:type, _} = selector), do: [selector | path]
  defp extend(_path, :deep), do: [:deep]
  defp extend([:tail | _] = path, :tail), do: path
  defp extend([:tail | path], :head), do: extend(path, :head)

  defp extend(path, selector) do
    if Enum.count(path, &(&1 == selector)) == @max_repeated or length(path) == @max_path,
      do: [:deep],
      else: [selector | path]
  end

  @doc "Whether an alternative may be of a type."
  def possible_type?({:sym, _, path}, type), do: possible?(path, type)
  def possible_type?(key, type), do: type(key) in [type, :unknown]

  @doc "The type of an alternative, if it is known."
  def type({:atom, _}), do: :atom
  def type({:tuple, _, _}), do: :tuple
  def type({:fun, _}), do: :fun
  def type({:kind, :data}), do: :unknown
  def type({:kind, kind}), do: kind
  def type({:sym, _, [{:type, type} | _]}), do: type
  def type({:sym, _, [{:tag, _} | _]}), do: :tuple
  def type(type) when type in [:list, :map], do: type
  def type(_key), do: :unknown

  @doc "Selects the part of a value described by the path of a symbolic value."
  def follow(value, path), do: List.foldr(path, value, &follow_selector/2)

  defp follow_selector(:head, value), do: elements(value)
  defp follow_selector(:tail, value), do: value |> project(:tail) |> all_tails()
  defp follow_selector(:deep, value), do: deep(value)
  defp follow_selector(selector, value), do: project(value, selector)

  defp all_tails(%{list: {:items, [_ | _] = items}} = value),
    do: %{value | list: {:many, join(items), none()}}

  defp all_tails(value), do: value

  # Everything that can be selected from a value, including itself.
  defp deep(value) do
    for {key, payload} <- value, reduce: none() do
      result -> key |> deep_parts(payload) |> join() |> join(result)
    end
  end

  defp deep_parts({:sym, root, path}, args), do: [%{{:sym, root, extend(path, :deep)} => args}]
  defp deep_parts({:rec, key, path}, []), do: [%{{:rec, key, extend(path, :deep)} => []}]

  defp deep_parts(:map, {fields, other} = payload) do
    keys = Enum.map(Map.keys(fields), &from_term/1)
    [%{map: payload} | Enum.map([other | keys ++ Map.values(fields)], &deep/1)]
  end

  # Captured variables cannot be selected.
  defp deep_parts({:fun, _} = key, captured), do: [%{key => captured}]

  defp deep_parts(key, payload) do
    {_, parts} = map_payload(key, payload, [], &{&1, [deep(&1) | &2]})
    [%{key => payload} | parts]
  end

  @doc "The join of all list elements."
  def elements(value),
    do: join(project(value, :head), value |> project(:tail) |> all_tails() |> project(:head))

  @doc "Replaces an element of tuples, which have `size` elements if that is known."
  def put_element(tuple, index, size, new) do
    tuple
    |> Enum.map(fn
      {{:tuple, _, _}, elements} when index < length(elements) ->
        tuple(List.replace_at(elements, index, new))

      {{:tuple, _, _}, _elements} ->
        none()

      {key, payload} ->
        case type(key) do
          type when type not in [:tuple, :unknown] ->
            none()

          _ when is_integer(size) and index < size ->
            unknown = %{key => payload}

            0..(size - 1)
            |> Enum.map(&project(unknown, {:elem, &1, size, :none}))
            |> List.replace_at(index, new)
            |> tuple()

          _ ->
            join(widen(%{key => payload}), widen(new))
        end
    end)
    |> join()
  end

  @doc "Stores `new` under a key of a map. `:any` stands for an unknown key."
  def put_key(value, key, new) do
    {maps, rest} = Map.split(value, [:map])

    updated =
      case {maps, key} do
        {%{map: {fields, other}}, {:key, key}} -> map(Map.put(fields, key, new), other)
        {%{map: {fields, other}}, :any} -> map(put_any(fields, new), join(other, new))
        {%{}, _} -> none()
      end

    if rest == %{}, do: updated, else: join(updated, put_unknown(rest, key, new))
  end

  # A map is assumed to be a struct only if the key `:__struct__` is written out somewhere.
  # Otherwise, any map with computed keys could be one.
  defp put_any(fields, new) do
    Map.new(fields, fn
      {:__struct__, struct} -> {:__struct__, struct}
      {key, value} -> {key, join(value, new)}
    end)
  end

  # The fields of `value` are unknown, but updating one of them does not change its type.
  defp put_unknown(value, key, new) do
    fields = %{__struct__: project(value, {:key, :__struct__})}
    other = project(value, :any)

    case key do
      {:key, key} -> map(Map.put(fields, key, new), other)
      :any -> map(fields, join(other, new))
    end
  end

  ## Capabilities

  @doc "All capabilities reachable through a value."
  @spec capabilities(t | {:values, [t]}) :: MapSet.t(capability)
  def capabilities(value), do: capabilities(value, %{})

  # `binders` holds functions computing the capabilities of enclosing recursive alternatives. They
  # are rarely needed, but costly.
  defp capabilities({:values, values}, binders), do: union(values, binders)

  defp capabilities(value, binders) do
    for alternative <- value, reduce: MapSet.new() do
      acc -> unite(alternative_capabilities(alternative, binders), acc)
    end
  end

  defp alternative_capabilities({key, payload}, binders) do
    case {key, payload} do
      {{:tuple, _, _}, elements} ->
        elements
        |> union(binders)
        |> unite(given_by_name(elements))
        |> unite(given_next_to(elements))

      {:list, {:items, items}} ->
        items
        |> union(binders)
        |> unite(given_by_name(items))
        |> unite(given_next_to(items))
        |> unite(given_as_keywords(items))

      {:list, {:many, element, improper}} ->
        union([element, improper], binders)

      {:map, {fields, other}} ->
        types = fields |> Map.get(:__struct__, none()) |> Map.delete({:atom, nil})
        structs = for {:atom, name} <- Map.keys(types), into: MapSet.new(), do: {:struct, name}
        keys = for name <- Map.keys(fields), is_atom(name), alias?(name), do: atom(name)

        [other | keys ++ Map.values(fields)]
        |> union(binders)
        |> MapSet.union(structs)
        |> unite(given_as_map(fields))

      {{:fun, id} = key, captured} ->
        captured
        |> union(Map.put_new(binders, key, &MapSet.new/0))
        |> unite(separate_names(captured))
        |> MapSet.put({:fun, id})

      {{:atom, name}, marks} ->
        if alias?(name), do: MapSet.new([{:module, name}]), else: union(marks, binders)

      {{:kind, :atom}, _made} ->
        MapSet.new([:atom])

      {:opaque, capabilities} ->
        capabilities

      {{:sym, root, _}, []} when elem(root, 0) in [:param, :returned] ->
        MapSet.new([root])

      # Everything returned by a function is reachable through it. The same is assumed for data and
      # the implementations of its protocols.
      {{:sym, {:result, op, head}, _}, args}
      when op == :apply or elem(op, 0) in [:dispatch, :dispatch_struct] ->
        MapSet.put(union([head | args], binders), :results)

      # The callee is only known by name, so nothing is known about what it returns.
      {{:sym, {:result, op, head}, _}, args} ->
        op = with {:remote, name} <- op, do: {:remote, name, length(args)}
        head |> capabilities(binders) |> returned(op)

      {{:rec, key, _}, []} ->
        Map.get(binders, key, &MapSet.new/0).()

      _ ->
        MapSet.new()
    end
  end

  # What is returned by calling a module by name. Functions are no modules, and what calling them
  # returns already counts as reachable through them.
  defp returned(capabilities, op) do
    for capability <- MapSet.to_list(capabilities), reduce: MapSet.new() do
      acc ->
        case capability do
          {:fun, _} -> acc
          {:mfa, _, _, _} -> acc
          :named -> acc
          {:param, index} -> MapSet.put(acc, {:returned, index, op})
          # Only one call is remembered.
          {:returned, index, _} -> MapSet.put(acc, {:returned, index, :any})
          _ -> acc |> MapSet.put(:dynamic) |> MapSet.put(:function)
        end
    end
  end

  defp union(values, binders) do
    for value <- values, reduce: MapSet.new() do
      acc -> unite(capabilities(value, binders), acc)
    end
  end

  # Most values have no capabilities at all, and others often have the same. If nothing is added, this
  # returns the same term instead of a copy, as comparing it to others is much faster then.
  defp unite(left, right) do
    cond do
      MapSet.size(left) == 0 or left == right -> right
      MapSet.size(right) == 0 -> left
      true -> left |> MapSet.union(right) |> same_as(left, right)
    end
  end

  defp same_as(united, left, right) do
    cond do
      MapSet.size(united) == MapSet.size(left) -> left
      MapSet.size(united) == MapSet.size(right) -> right
      true -> united
    end
  end

  @doc "The functions given as a module, a name and arguments which are next to each other."
  @spec given_by_name([t]) :: MapSet.t(capability)
  def given_by_name([module, name, args | _] = values) do
    unite(by_name(module, name, count(args)), given_by_name(skip_same(values)))
  end

  def given_by_name(_values), do: MapSet.new()

  # Once their structure is lost, all fields of a large record have the same value.
  defp skip_same([same, same, same | [same | _] = values]), do: skip_same([same, same | values])
  defp skip_same([_ | values]), do: values

  # The functions given as a module next to a name, such as `{module, name}`, `{module, name, arity}` or
  # `{module, {name, args}}`. Most modules are next to other data, so both have to be known here or by
  # a caller. If arguments follow, `given_by_name/1` is more precise.
  defp given_next_to([module | [name | rest] = values]) do
    found =
      case only_module(module) do
        [] ->
          MapSet.new()

        modules ->
          if arguments?(rest), do: MapSet.new(), else: combine_atoms(modules, [first(name)])
      end

    unite(found, given_next_to(values))
  end

  defp given_next_to(_values), do: MapSet.new()

  defp arguments?([args | _]), do: count(args) != nil
  defp arguments?([]), do: false

  defp first(value) when map_size(value) == 1 do
    case Map.to_list(value) do
      [{{:tuple, _, _}, [name | _]}] -> name
      _ -> value
    end
  end

  defp first(value), do: value

  # The same as a map, such as `%{module: module, function: name}`, or as keywords. Structs have a
  # meaning of their own.
  defp given_as_map(fields) when is_map_key(fields, :__struct__) or map_size(fields) < 2,
    do: MapSet.new()

  defp given_as_map(fields),
    do: fields |> Enum.flat_map(&only_module(elem(&1, 1))) |> combine_atoms(Map.values(fields))

  defp given_as_keywords([_, _ | _] = items) do
    values =
      for item when map_size(item) == 1 <- items,
          [{{:tuple, 2, {:atom, _}}, [_key, value]}] <- [Map.to_list(item)],
          do: value

    values |> Enum.flat_map(&only_module/1) |> combine_atoms(values)
  end

  defp given_as_keywords(_items), do: MapSet.new()

  # This is asked for all pairs and maps, and few of them have a module.
  defp combine_atoms([], _names), do: MapSet.new()

  defp combine_atoms(modules, names) do
    for name when map_size(name) == 1 <- names,
        [part] when part != :unknown <- [name |> Map.to_list() |> hd() |> name_part()],
        module <- modules,
        module != part,
        into: MapSet.new(),
        do: {:mfa, module, part, :any}
  end

  defp only_module(value) when map_size(value) == 1 do
    case Map.to_list(value) do
      [{{:atom, _}, _} = alternative] -> module_part(alternative)
      [{{:sym, {:param, _}, _}, _} = alternative] -> module_part(alternative)
      _ -> []
    end
  end

  defp only_module(_value), do: []

  @doc """
  The same if the module and the name may be anywhere, as among captured variables.

  Their number of arguments is `:separate`. This only matters to code that calls a function by name,
  as in `fn -> apply(module, name, []) end`. Otherwise these are just two atoms.
  """
  @spec separate_names([t]) :: MapSet.t(capability)
  def separate_names(values) do
    values = Enum.with_index(values)

    for {module, i} <- values, {name, j} <- values, i != j, reduce: MapSet.new() do
      found -> unite(by_name(module, name, :separate), found)
    end
  end

  defp by_name(_module, _name, nil), do: MapSet.new()

  # There may be hundreds of modules, and this is asked for all fields of every tuple.
  defp by_name(module, name, count) do
    case some_modules(module) do
      [] ->
        MapSet.new()

      modules when length(modules) > @max_combinations ->
        if Enum.any?(name, &(name_part(&1) != [])),
          do: MapSet.new(unknown_name(count)),
          else: MapSet.new()

      modules ->
        combine_names(modules, parts(name, &name_part/1), count)
    end
  end

  # As many as it takes to have too many, or else all.
  defp some_modules(module) do
    Enum.reduce_while(module, [], fn alternative, found ->
      found =
        case alternative do
          {:opaque, capabilities} -> capabilities |> MapSet.to_list() |> some_modules(found)
          _ -> Enum.uniq(found ++ module_part(alternative))
        end

      if length(found) > @max_combinations, do: {:halt, found}, else: {:cont, found}
    end)
  end

  defp some_modules(capabilities, found) do
    Enum.reduce_while(capabilities, found, fn capability, found ->
      case module_of_capability(capability) do
        [part] when length(found) <= @max_combinations ->
          {:cont, if(part in found, do: found, else: [part | found])}

        [_part] ->
          {:halt, found}

        [] ->
          {:cont, found}
      end
    end)
  end

  # Few functions are given by a value of so many. This is other data, such as a syntax tree.
  defp combine_names(modules, names, count)
       when length(modules) * length(names) > @max_combinations,
       do: MapSet.new(unknown_name(count))

  defp combine_names(modules, names, count) do
    for module <- modules,
        name <- names,
        named <- combine(module, name, count),
        into: MapSet.new() do
      named
    end
  end

  # Whether there is such a function decides if it is taken for one. Without arguments it is only one
  # where it is meant to be called, since syntax trees are full of names next to empty lists.
  defp combine(:made, {:atom, _} = name, count) when count in 1..@max_items//1,
    do: [{:mfa, :made, name, count} | unknown_name(count)]

  defp combine({:atom, _} = module, :made, count) when count in 1..@max_items//1,
    do: [{:mfa, module, :made, count} | unknown_name(count)]

  defp combine(:made, {:param, _} = name, count) when count in 1..@max_items//1,
    do: [{:mfa, :made, name, count}]

  defp combine({:param, _} = module, :made, count) when count in 1..@max_items//1,
    do: [{:mfa, module, :made, count}]

  defp combine(module, name, count) when :made in [module, name] do
    [module, name] = for part <- [module, name], do: if(part == :made, do: :unknown, else: part)
    combine(module, name, count)
  end

  # If too little is known, this could be any data.
  defp combine(:unknown, :unknown, _count), do: []
  defp combine(:unknown, {:atom, _}, count), do: unknown_name(count)
  defp combine({:atom, _}, :unknown, count), do: unknown_name(count)

  defp combine(module, name, count)
       when count in [:any, :separate] and :unknown in [module, name],
       do: []

  defp combine(module, name, count), do: [{:mfa, module, name, count}]

  @doc "What is left of a function given by name if its name is lost."
  @spec unknown_name(count) :: [capability]
  def unknown_name(count) when count in [:any, :separate], do: []
  def unknown_name(_count), do: [:named]

  @doc "The modules and the names of functions that may be found in a value."
  @spec name_parts(t) :: {modules :: [mfa_part], names :: [mfa_part]}
  def name_parts(value) do
    value = follow(value, [:deep])
    {parts(value, &module_part/1), parts(value, &name_part/1)}
  end

  @doc "Replaces parameters in a function given by name, where `parts` has the `name_parts/1` of each."
  @spec substitute_name(capability, %{non_neg_integer => tuple}) :: MapSet.t(capability)
  def substitute_name({:mfa, module, name, count}, parts) do
    modules = with({:param, index} <- module, do: elem(parts[index], 0), else: (_ -> [module]))
    names = with({:param, index} <- name, do: elem(parts[index], 1), else: (_ -> [name]))
    combine_names(modules, names, count)
  end

  defp parts(value, fun), do: value |> Enum.flat_map(fun) |> Enum.uniq()

  defp module_part({{:atom, atom} = part, marks}),
    do: if(marks != [] or alias?(atom), do: [part], else: [])

  defp module_part({:opaque, capabilities}),
    do: capabilities |> MapSet.to_list() |> Enum.flat_map(&module_of_capability/1)

  defp module_part(alternative), do: unknown_part(alternative)

  defp module_of_capability({:module, module}), do: [{:atom, module}]
  defp module_of_capability({:param, index}), do: [{:param, index}]
  defp module_of_capability({:returned, _, _}), do: [:unknown]

  defp module_of_capability(capability) when capability in [:dynamic, :atom, :results],
    do: [:unknown]

  defp module_of_capability(_capability), do: []

  # Often found instead of a name which is missing.
  defp name_part({{:atom, atom}, _marks}) when atom in [nil, true, false], do: []
  defp name_part({{:atom, _} = part, _marks}), do: [part]

  defp name_part({:opaque, capabilities}) do
    [:unknown | for({:param, index} <- MapSet.to_list(capabilities), do: {:param, index})]
  end

  defp name_part(alternative), do: unknown_part(alternative)

  defp unknown_part({{:kind, :atom}, [_]}), do: [:made]
  # The path would be forgotten by widening, and there may be many.
  defp unknown_part({{:sym, {:param, index}, _path}, _}), do: [{:param, index}]
  defp unknown_part({{:sym, _, _}, _}), do: [:unknown]
  defp unknown_part({{:kind, kind}, _}) when kind in [:atom, :data], do: [:unknown]
  defp unknown_part(_alternative), do: []

  # The least number of arguments in a list, `:any` if this may be one, or `nil` if it is none.
  defp count(%{list: {:items, items}}), do: min(length(items), @max_items)
  defp count(%{list: _}), do: 0

  defp count(value) do
    list? =
      Enum.any?(value, fn {key, _} ->
        key in [:opaque, {:kind, :data}] or match?({:sym, _, _}, key)
      end)

    if list?, do: :any
  end

  @doc "Forgets everything but the capabilities."
  def widen(value), do: opaque(capabilities(value))

  ## Normalization

  # Creates an alternative that may contain itself. Inner occurrences of `key` are merged into
  # the outer one and replaced by a reference to it.
  defp collapse(key, args) do
    {args, hoisted} = Enum.map_reduce(args, [], &extract(&1, key, %{}, &2))
    args = Enum.reduce(hoisted, args, &zip_join/2)
    %{key => args}
  end

  # Returns the value without occurrences of `key`, and the payloads of these occurrences.
  # `between` holds the capabilities of recursive alternatives between the two. A payload moved
  # out of them must not refer to them anymore.
  defp extract(value, key, between, hoisted) do
    Enum.reduce(value, {none(), hoisted}, fn {inner, payload}, {result, hoisted} ->
      case occurrence(inner, key) do
        {:ok, path} ->
          payload = Enum.map(payload, &unbind(&1, between))
          {join(result, %{{:rec, key, path} => []}), [payload | hoisted]}

        :error ->
          between =
            if binder?(inner),
              do: bind(between, inner, payload),
              else: between

          {payload, hoisted} =
            map_payload(inner, payload, hoisted, &extract(&1, key, between, &2))

          {join(result, %{inner => payload}), hoisted}
      end
    end)
  end

  defp occurrence({:sym, root, path}, {:sym, root, []}), do: {:ok, path}
  defp occurrence(key, key), do: {:ok, []}
  defp occurrence(_inner, _key), do: :error

  defp binder?({:fun, _}), do: true
  defp binder?({:sym, {:result, _, _}, _}), do: true
  defp binder?(_key), do: false

  defp bind(binders, key, payload) do
    Map.put(binders, binder_key(key), fn -> alternative_capabilities({key, payload}, binders) end)
  end

  defp binder_key({:sym, root, _path}), do: {:sym, root, []}
  defp binder_key(key), do: key

  defp unbind(value, between) when between == %{}, do: value

  defp unbind(value, between) do
    for {key, payload} <- value, reduce: none() do
      result ->
        case key do
          {:rec, binder, _} when is_map_key(between, binder) ->
            join(result, opaque(between[binder].()))

          _ ->
            {payload, _} = map_payload(key, payload, nil, &{unbind(&1, between), &2})
            join(result, %{key => payload})
        end
    end
  end

  @doc "Maps the values inside of an alternative, threading an accumulator."
  def map_payload(:list, {:items, items}, acc, fun) do
    {items, acc} = Enum.map_reduce(items, acc, fun)
    {{:items, items}, acc}
  end

  def map_payload(:list, {:many, element, improper}, acc, fun) do
    {element, acc} = fun.(element, acc)
    {improper, acc} = fun.(improper, acc)
    {many(element, improper), acc}
  end

  def map_payload(:map, {fields, other}, acc, fun) do
    {fields, acc} =
      Enum.map_reduce(fields, acc, fn {key, value}, acc ->
        {value, acc} = fun.(value, acc)
        {{key, value}, acc}
      end)

    {other, acc} = fun.(other, acc)
    {{Map.new(fields), other}, acc}
  end

  def map_payload(:opaque, capabilities, acc, _fun), do: {capabilities, acc}
  def map_payload(_key, values, acc, fun), do: Enum.map_reduce(values, acc, fun)

  # The tail may turn out to be a list. Its elements are those of the whole list then.
  defp many(element, %{list: list} = improper) do
    {more, rest} =
      case list do
        {:items, items} -> {join(items), none()}
        {:many, more, rest} -> {more, rest}
      end

    many(join(element, more), improper |> Map.delete(:list) |> join(rest))
  end

  defp many(element, improper), do: {:many, element, improper}

  @doc """
  Bounds the size of a value by widening its deepest parts.

  If there are few parts, each gets a share, so that a large one does not affect the others.
  """
  def normalize(value, depth \\ @max_depth, max_size \\ @max_size)

  def normalize({:values, values}, depth, max_size),
    do: {:values, Enum.map(values, &normalize(&1, depth, max_size))}

  def normalize(value, 1, _max_size), do: flatten(value)

  def normalize(value, depth, max_size) do
    if small?(value), do: value, else: limit_size(value, depth, max_size)
  end

  # Whether there obviously is nothing to do.
  defp small?(value) when map_size(value) == 0, do: true

  defp small?(value) when map_size(value) == 1 do
    [{key, payload}] = Map.to_list(value)
    flat?(key, payload)
  end

  defp small?(_value), do: false

  defp limit_size(value, depth, max_size) do
    limited = limit(value, depth, %{})
    share = div(max_size, max(parts(limited), 1))

    cond do
      size(limited) <= max_size -> limited
      share < @min_share or share == max_size -> normalize(limited, depth - 1, max_size)
      true -> map_parts(limited, &normalize(&1, depth - 1, share))
    end
  end

  defp parts(value) do
    Enum.reduce(value, 0, fn {key, payload}, count ->
      {_, count} = map_payload(key, payload, count, &{&1, &2 + 1})
      count
    end)
  end

  defp map_parts(value, fun) do
    for {key, payload} <- value, reduce: none() do
      result ->
        {payload, _} = map_payload(key, payload, nil, &{fun.(&1), &2})
        join(result, %{key => payload})
    end
  end

  @doc """
  Forgets the structure of a value except for its type.

  The type decides whether it can be called, and which implementation of a protocol is used.
  """
  def flatten(value) do
    flat =
      for {key, payload} <- limit_width(value), reduce: none() do
        result -> key |> flatten_alternative(payload) |> join(result)
      end

    # Something has to be left of functions given by name, or a value could shrink when it is joined.
    before = capabilities(value)
    left = capabilities(flat)

    # These are mostly equal, and there may be hundreds of them.
    lost = if before == left, do: MapSet.new(), else: MapSet.difference(before, left)
    flat = if MapSet.size(lost) == 0, do: flat, else: join(flat, opaque(lost))
    absorb(flat, %{})
  end

  defp flatten_alternative(key, payload) do
    contents = widen(%{key => payload})

    case {key, payload} do
      # Calling a function that is only known as a capability would also call everything it captured.
      {{:fun, _}, captured} ->
        %{key => Enum.map(captured, &widen/1)}

      {:list, {:items, []}} ->
        %{key => payload}

      {:list, {:many, _, improper}} when improper != %{} ->
        %{key => {:many, contents, contents}}

      {:list, _} ->
        list(contents)

      {:map, {fields, other}} ->
        struct = field(fields, :__struct__, other)
        struct = if Enum.all?(struct, &match?({{:atom, _}, _}, &1)), do: struct, else: contents
        map(%{__struct__: struct}, contents)

      # Results are often tuples like `{:ok, value}`.
      {{:tuple, _, _}, elements} ->
        %{key => Enum.map(elements, &flatten_element/1)}

      {_, []} ->
        %{key => payload}

      _ ->
        contents
    end
  end

  defp flatten_element(element) do
    {tuples, others} = Map.split_with(element, &match?({{:tuple, _, _}, _}, &1))
    others |> flatten() |> join(if tuples == %{}, do: none(), else: widen(tuples)) |> absorb(%{})
  end

  defp limit_width(value) do
    value
    |> limit_width(&match?({{:atom, _}, _}, &1), @max_atoms, fn _ -> kind(:atom) end)
    |> limit_width(&match?({{:sym, _, _}, _}, &1), @max_symbols, &merge_symbols/1)
    |> limit_width(&match?({{:tuple, _, _}, _}, &1), @max_tuples, &merge_tuples/1)
    |> merge_untagged()
  end

  defp limit(value, depth, binders) do
    limited =
      for {key, payload} <- limit_width(value), reduce: none() do
        result -> join(result, limit_alternative(key, payload, depth, binders))
      end

    absorb(limited, binders)
  end

  # Removes alternatives that are covered by a more general one. Without this, joining a widened
  # value with its previous parts would undo the widening, and inference might not terminate.
  defp absorb(value, _binders) when map_size(value) <= 1, do: value

  defp absorb(value, binders) do
    Map.reject(value, fn
      {{:atom, _}, _} ->
        is_map_key(value, {:kind, :atom})

      {{:sym, root, path} = key, payload} ->
        covered_symbol?(value, root, path) or covered_by_opaque?(value, key, payload, binders)

      {key, payload} ->
        covered_by_opaque?(value, key, payload, binders)
    end)
  end

  defp covered_symbol?(_value, _root, [:deep]), do: false

  defp covered_symbol?(value, root, [{filter, _} | path])
       when filter in [:type, :not_type, :tag],
       do: is_map_key(value, {:sym, root, path}) or covered_symbol?(value, root, path)

  defp covered_symbol?(value, root, _path), do: is_map_key(value, {:sym, root, [:deep]})

  defp covered_by_opaque?(%{opaque: capabilities}, key, payload, binders) when key != :opaque do
    (compound?(key) or (result?(key) and MapSet.member?(capabilities, :dynamic))) and
      subset?(alternative_capabilities({key, payload}, binders), capabilities)
  end

  defp covered_by_opaque?(_value, _key, _payload, _binders), do: false

  # Sets are often equal, and comparing them is fast if they are the same term.
  defp subset?(left, right),
    do: left == right or (MapSet.size(left) < MapSet.size(right) and MapSet.subset?(left, right))

  defp compound?(key), do: key in [:list, :map] or elem(key, 0) in [:tuple, :fun]

  # The result of a callback may be anything if there is something unknown anyway. Without that, it
  # is known better than its capabilities are.
  defp result?(key), do: match?({:sym, {:result, _op, _head}, _path}, key)

  @doc "Drops the paths of symbolic values, which leaves at most one for every root."
  def merge_symbols(symbols) do
    for {{:sym, root, _path}, args} <- symbols, reduce: none() do
      result -> join(result, %{{:sym, root, [:deep]} => args})
    end
  end

  @doc "The same, but also drops what was called to get a result."
  def merge_roots(symbols) do
    for {{:sym, root, _path}, args} <- symbols, reduce: Map.take(symbols, [:opaque]) do
      result ->
        root = with {:returned, index, _op} <- root, do: {:returned, index, :any}
        join(result, %{{:sym, root, [:deep]} => args})
    end
  end

  # Tuples stay merged with those of unknown tag. Otherwise, a value could shrink when it is joined.
  defp merge_untagged(value) do
    case for {:tuple, size, :none} <- Map.keys(value), do: size do
      [] ->
        value

      sizes ->
        {tuples, rest} = Map.split_with(value, &match?({{:tuple, _, _}, _}, &1))
        {matching, others} = Map.split_with(tuples, fn {{_, size, _}, _} -> size in sizes end)
        rest |> Map.merge(others) |> Map.merge(merge_tuples(matching))
    end
  end

  defp merge_tuples(tuples) do
    for {{:tuple, size, _tag}, elements} <- tuples, reduce: none() do
      result -> join(result, %{{:tuple, size, :none} => elements})
    end
  end

  defp limit_width(value, _match?, max, _widen) when map_size(value) <= max, do: value

  defp limit_width(value, match?, max, widen) do
    {matching, rest} = Map.split_with(value, match?)
    if map_size(matching) > max, do: join(rest, widen.(matching)), else: value
  end

  defp limit_alternative(key, payload, depth, binders) do
    alternative = %{key => payload}

    cond do
      flat?(key, payload) ->
        alternative

      depth <= head_depth(key) or wide?(key, payload) ->
        opaque(capabilities(alternative, binders))

      true ->
        binders =
          if binder?(key),
            do: bind(binders, key, payload),
            else: binders

        depth = min(depth - 1, max_payload_depth(key))
        {payload, _} = map_payload(key, payload, nil, &{limit(&1, depth, binders), &2})
        %{key => payload}
    end
  end

  # Callbacks are often given what other callbacks have returned, as in the loop of a server.
  defp max_payload_depth({:sym, {:result, _, _}, _}), do: @max_argument_depth
  defp max_payload_depth(_key), do: @max_depth

  defp flat?(:list, {:items, []}), do: true
  defp flat?(:list, _), do: false
  defp flat?(:map, {fields, other}), do: fields == %{} and other == %{}
  defp flat?(:opaque, _), do: true
  defp flat?({:kind, _}, _), do: true
  defp flat?({:sym, {:result, _, _}, _}, _), do: false
  defp flat?(_key, payload), do: payload == []

  defp wide?(:map, {fields, _}), do: map_size(fields) > @max_fields
  defp wide?({:tuple, size, _}, _), do: size > @max_fields
  defp wide?(_key, _payload), do: false

  defp size(value) do
    Enum.reduce(value, 0, fn {key, payload}, total ->
      {_, total} = map_payload(key, payload, total + 1 + head_size(key), &{&1, &2 + size(&1)})
      total
    end)
  end

  defp head_depth({:sym, {:result, _, head}, _}),
    do: 1 + (head |> Map.keys() |> Enum.map(&head_depth/1) |> Enum.max())

  defp head_depth(_key), do: 0

  defp head_size({:sym, {:result, _, head}, _}), do: size(head)
  defp head_size(_key), do: 0
end
