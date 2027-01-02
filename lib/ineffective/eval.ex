defmodule Ineffective.Eval do
  @moduledoc """
  Evaluates the body of a function, yielding its summary.

  This is an abstract interpreter for the language described in `Ineffective.Core`: it computes
  the abstract value of every expression, considers all clauses that may match, and collects the
  effects of all calls.
  """

  alias Ineffective.{Beam, Call, Effects, Guard, Primitive, Value}

  @doc """
  Computes the summary of a function, given the summaries in `call_state`.

  `selection` tells the values or types of some parameters, by index.
  """
  @spec summary(Call.t(), Ineffective.Core.function_ir(), Call.selection()) :: Call.outcome()
  def summary(call_state, %{params: params, body: body}, selection \\ %{}) do
    env =
      for {name, index} <- Enum.with_index(params),
          into: %{},
          do: {name, parameter(index, selection[index])}

    {value, state} = eval(body, env, %{call: call_state, effects: Effects.none()})
    {Effects.release_rethrown(state.effects), value, state.call}
  end

  defp parameter(index, nil), do: Value.param(index)
  defp parameter(_index, {:atom, atom}), do: Value.atom(atom)

  defp parameter(index, {:type, type}) when type in [:atom, :fun, :list, :map, :tuple],
    do: Value.project(Value.param(index), {:type, type})

  # There is nothing else to know about other types.
  defp parameter(_index, {:type, type}), do: Value.kind(type)

  defp eval({:value, value}, _env, state), do: {value, state}
  defp eval({:var, name}, env, state), do: {Map.fetch!(env, name), state}
  defp eval(:crash, _env, state), do: {Value.none(), state}

  defp eval({:values, exprs}, env, state) do
    {values, state} = eval_all(exprs, env, state)
    {{:values, values}, state}
  end

  defp eval({:tuple, exprs}, env, state) do
    {values, state} = eval_all(exprs, env, state)
    {Value.tuple(values), state}
  end

  defp eval({:cons, head, tail}, env, state) do
    {head, state} = eval(head, env, state)
    {tail, state} = eval(tail, env, state)
    {Value.cons(head, tail), state}
  end

  defp eval({:map, base, pairs}, env, state) do
    {base, state} = if base, do: eval(base, env, state), else: {Value.map(%{}), state}

    Enum.reduce(pairs, {base, state}, fn {key, expr}, {map, state} ->
      {value, state} = eval(expr, env, state)

      case key do
        {:const, term} ->
          {Value.put_key(map, {:key, term}, value), state}

        {:expr, key} ->
          {key, state} = eval(key, env, state)

          case Primitive.selector(key) do
            :any -> {Value.put_key(map, :any, Value.join(key, value)), state}
            selector -> {Value.put_key(map, selector, value), state}
          end
      end
    end)
  end

  defp eval({:record, exprs}, env, state) do
    {values, state} = eval_all(exprs, env, state)
    {Value.widen({:values, values}), state}
  end

  defp eval({:binary, exprs}, env, state) do
    {_values, state} = eval_all(exprs, env, state)
    {Value.kind(:bitstring), state}
  end

  defp eval({:fun, id, captures}, env, state),
    do: {Value.fun(id, Enum.map(captures, &Map.fetch!(env, &1))), state}

  defp eval({:let, names, expr, body}, env, state) do
    {value, state} = eval(expr, env, state)
    eval(body, bind(env, names, value), state)
  end

  defp eval({:seq, expr, body}, env, state) do
    {_value, state} = eval(expr, env, state)
    eval(body, env, state)
  end

  defp eval({:case, expr, clauses}, env, state) do
    {value, state} = eval(expr, env, state)
    subjects = with {:values, values} <- value, do: values, else: (value -> [value])
    clauses(clauses, subjects, env, Value.none(), state)
  end

  defp eval({:element, index, expr}, env, state) do
    {value, state} = eval(expr, env, state)
    {Value.project(value, {:elem, index}), state}
  end

  defp eval({:put_element, index, size, tuple, new}, env, state) do
    {tuple, state} = eval(tuple, env, state)
    {new, state} = eval(new, env, state)
    {Value.put_element(tuple, index, size, new), state}
  end

  defp eval({:find, key, list}, env, state) do
    {key, state} = eval(key, env, state)
    {list, state} = eval(list, env, state)
    tuples = Value.elements(list)

    found =
      case Map.keys(key) do
        [{:atom, tag}] -> Value.project(tuples, {:tag, tag})
        _ -> tuples
      end

    {Value.join(found, Value.atom(false)), state}
  end

  defp eval({:apply, site, {:fun, id, []}, args}, env, state) do
    literals = literals(args, env)
    {args, state} = eval_all(args, env, state)
    outcome(state, site, Call.invoke(state.call, id, args, literals))
  end

  defp eval({:apply, site, fun, args}, env, state) do
    {fun, state} = eval(fun, env, state)
    {args, state} = eval_all(args, env, state)
    run(state, site, :apply, [fun | args])
  end

  defp eval({:call, site, ir, name, args}, env, state) do
    {module, state} = eval(ir, env, state)
    {name, state} = eval(name, env, state)
    literals = literals(args, env)
    {args, state} = eval_all(args, env, state)

    case {Map.keys(module), Map.keys(name)} do
      {[{:atom, module}], [{:atom, name}]} ->
        cond do
          # Written out, unlike an atom that got here as data.
          match?({:value, _}, ir) ->
            state |> outcome(site, Call.remote(state.call, module, name, args, literals))

          true ->
            run(state, site, {:remote, name}, [Value.atom(module) | args])
        end

      {_, [{:atom, name}]} ->
        run(state, site, {:remote, name}, [module | args])

      _ ->
        run(state, site, :apply_mfa, [module, name, Value.items(args)])
    end
  end

  defp eval({:primop, site, name, args}, env, state) do
    {args, state} = eval_all(args, env, state)
    primop(state, site, name, args)
  end

  defp eval({:try, expr, names, body, handler_names, handler}, env, state) do
    {value, tried, state} = isolated(expr, env, state)

    # Any expression can fail, for example by not matching. Such failures can be handled, but they
    # are no effects themselves.
    classes =
      [error: true] ++
        for {class, label} <- [throw: :throw, exit: :exit],
            Effects.may_raise?(tried, label),
            do: {class, true}

    {handled_value, handled, uncaught, state} =
      handle(Keyword.keys(classes), tried.raised, handler_names, handler, env, state)

    caught =
      for {class, label} <- [error: :raise, throw: :throw, exit: :exit],
          class not in uncaught,
          do: label

    {types, unknown, state} =
      if :raise in caught,
        do: {[], Effects.none(), state},
        else: caught_types(Effects.raised_types(tried), handler_names, handler, env, state)

    state = add(state, Effects.join(Effects.handle(tried, caught ++ types), handled))
    state = add(state, unknown)
    {value, state} = eval(body, bind(env, names, value), state)
    {Value.join(value, handled_value), state}
  end

  defp eval({:catch, expr}, env, state) do
    {value, effects, state} = isolated(expr, env, state)
    state = add(state, Effects.handle(effects, Effects.exceptions()))
    caught = [Value.opaque([:dynamic]) | Map.values(effects.raised)]
    {Value.join([value | caught]), state}
  end

  # A variable has the value of a literal in a variant of a function made for this one.
  defp literals(args, env) do
    for {arg, index} <- Enum.with_index(args),
        value = with({:var, name} <- arg, do: {:value, Map.fetch!(env, name)}),
        {:value, value} <- [value],
        [{:atom, atom}] <- [Map.keys(value)],
        into: %{},
        do: {index, atom}
  end

  defp eval_all(exprs, env, state), do: Enum.map_reduce(exprs, state, &eval(&1, env, &2))

  defp bind(env, [name], value) do
    value = with {:values, [value]} <- value, do: value
    Map.put(env, name, value)
  end

  defp bind(env, names, {:values, values}), do: names |> Enum.zip(values) |> Enum.into(env)
  defp bind(env, names, _none), do: Enum.into(names, env, &{&1, Value.none()})

  defp add(state, effects), do: %{state | effects: Effects.join(state.effects, effects)}

  defp run(state, site, op, args), do: outcome(state, site, Call.run(state.call, op, args))

  defp outcome(state, site, {effects, value, call}),
    do: {value, add(%{state | call: call}, Call.locate(effects, site))}

  # Evaluates an expression without adding its effects to those of the function.
  defp isolated(expr, env, state) do
    {value, inner} = eval(expr, env, %{state | effects: Effects.none()})
    {value, inner.effects, %{state | call: inner.call}}
  end

  ## Exceptions

  # Handlers match on the class of an exception, and raise it again if no clause matches. They are
  # evaluated once per class to find out for which ones this can happen. If some errors are not
  # caught, `caught_types/5` does the same for every type of exception that is raised.
  #
  # What is known about the reason is joined with what is not, as not everything that raises is.
  defp handle(classes, raised, names, handler, env, state) do
    for class <- classes, reduce: {Value.none(), Effects.none(), [], state} do
      {value, effects, uncaught, state} ->
        known = Map.get(raised, label(class), Value.none())
        reason = Value.join(known, Value.opaque([:dynamic]))

        {more_value, more_effects, rethrown?, state} =
          handle_one(class, reason, names, handler, env, state)

        uncaught = if rethrown?, do: [class | uncaught], else: uncaught
        {Value.join(value, more_value), Effects.join(effects, more_effects), uncaught, state}
    end
  end

  # Most effects of the handler are not of interest, as they are found by `handle/6`. But only here, an
  # unknown exception which may be raised instead can be told from the caught one.
  defp caught_types(types, names, handler, env, state) do
    for {:raise, module} = type <- types, reduce: {[], Effects.none(), state} do
      {caught, unknown, state} ->
        fields = %{__struct__: Value.atom(module), __exception__: Value.atom(true)}
        exception = Value.map(fields, Value.opaque([:dynamic]))

        {_, effects, rethrown?, state} =
          handle_one(:error, exception, names, handler, env, state, &{:typed, &1})

        {if(rethrown?, do: caught, else: [type | caught]),
         Effects.join(unknown, %{Effects.none() | labels: Map.take(effects.labels, [:raise])}),
         state}
    end
  end

  defp label(:error), do: :raise
  defp label(class), do: class

  defp handle_one(class, reason, names, handler, env, state, mark \\ & &1) do
    [class_name, reason_name | rest] = names
    caught_name = mark.(reason_name)
    caught = %{{:caught, caught_name, class} => []}
    env = Map.put(env, class_name, Value.atom(class))
    env = Map.put(env, reason_name, Value.join(caught, reason))
    env = for name <- rest, into: env, do: {name, caught}

    {value, effects, state} = isolated(handler, env, state)
    {rethrown?, effects} = Effects.pop_label(effects, {:rethrow, caught_name})

    {value, effects, rethrown?, state}
  end

  defp primop(state, _site, :match_fail, _args), do: {Value.none(), state}

  defp primop(state, site, :raise, [stacktrace, _reason]) do
    labels =
      case for {:caught, name, _class} <- Map.keys(stacktrace), do: {:rethrow, name} do
        [] -> Effects.exceptions()
        labels -> labels
      end

    {Value.none(), add_labels(state, site, labels, :reraise)}
  end

  defp primop(state, site, :raw_raise, [class, reason, _stacktrace]) do
    labels = Primitive.raised(class, reason)
    state = add(state, Primitive.reasons(labels, reason))
    {Value.none(), add_labels(state, site, labels, :reraise)}
  end

  # A stacktrace mentions modules and functions, but only to describe what was called.
  defp primop(state, _site, :build_stacktrace, _args), do: {Value.kind(:data), state}

  defp primop(state, site, :recv_peek_message, _args) do
    state = add_labels(state, site, [:message], :receive)
    {{:values, [Value.boolean(), Value.opaque([:dynamic])]}, state}
  end

  defp primop(state, site, :recv_wait_timeout, _args),
    do: {Value.boolean(), add_labels(state, site, [:message], :receive)}

  defp primop(state, site, name, _args) when name in [:recv_next, :remove_message],
    do: {Value.atom(:ok), add_labels(state, site, [:message], :receive)}

  # `module.function` without parentheses is deprecated for modules in variables. It is supported
  # if the module is known, but not reported as unknown otherwise: any access to a field would be.
  defp primop(state, site, :module_field, [module, name]) do
    modules =
      Map.filter(module, fn {key, _} ->
        match?({:atom, _}, key) and Beam.exists?(state.call.beam, elem(key, 1))
      end)

    {value, state} = run(state, site, :apply_mfa, [modules, name, Value.items([])])
    {Value.tuple([Value.atom(:ok), value]), state}
  end

  defp primop(state, _site, :bs_init_writable, _args), do: {Value.kind(:bitstring), state}

  defp primop(state, site, name, _args),
    do: {Value.opaque([:dynamic]), add_labels(state, site, [:dynamic], {:unknown, name})}

  defp add_labels(state, site, labels, callee),
    do: Enum.reduce(labels, state, &add(&2, Effects.label(&1, [{site, callee}])))

  ## Pattern matching

  defp clauses([], _subjects, _env, result, state), do: {result, state}

  defp clauses([{patterns, guard, body} | rest], subjects, env, result, state) do
    with {certainty, clause_env} <- match_all(patterns, subjects, env),
         holds when holds != :no <- Guard.check(guard, clause_env) do
      clause_env = if holds == :maybe, do: Guard.narrow(guard, clause_env), else: clause_env
      {value, state} = eval(body, clause_env, state)
      result = Value.join(result, value)

      case {certainty, holds} do
        {:yes, :yes} ->
          {result, state}

        {:maybe, :yes} ->
          clauses(rest, exclude(patterns, subjects), env, result, state)

        {:yes, :maybe} ->
          clauses(rest, Guard.exclude(guard, patterns, subjects), env, result, state)

        {:maybe, :maybe} ->
          clauses(rest, subjects, env, result, state)
      end
    else
      :no -> clauses(rest, subjects, env, result, state)
    end
  end

  # An atom matched by a clause whose guard holds cannot reach the following ones.
  defp exclude([{:const, atom}], [subject]) when is_atom(atom),
    do: [Map.delete(subject, {:atom, atom})]

  defp exclude(_patterns, subjects), do: subjects

  # The certainty is `:yes` if the pattern matches all values described by the subject.
  defp match_all(patterns, subjects, env) when length(patterns) == length(subjects) do
    patterns
    |> Enum.zip(subjects)
    |> Enum.reduce_while({:yes, env}, fn {pattern, subject}, {certainty, env} ->
      case match(pattern, subject, env) do
        :no -> {:halt, :no}
        {:yes, env} -> {:cont, {certainty, env}}
        {:maybe, env} -> {:cont, {:maybe, env}}
      end
    end)
  end

  # The subject has several values, but does not return.
  defp match_all(_patterns, _subjects, _env), do: :no

  defp match({:var, name}, subject, env), do: {:yes, Map.put(env, name, subject)}

  defp match({:alias, name, pattern}, subject, env),
    do: match(pattern, subject, Map.put(env, name, matched(pattern, subject)))

  defp match({:const, atom}, subject, env) when is_atom(atom),
    do: match_alternatives(subject, env, &(&1 == {:atom, atom}), &(&1 == {:kind, :atom}))

  defp match({:const, []}, subject, env) do
    case subject do
      %{list: {:items, []}} when map_size(subject) == 1 -> {:yes, env}
      %{list: {:items, [_ | _]}} when map_size(subject) == 1 -> :no
      %{} -> match_alternatives(subject, env, fn _ -> false end, &(&1 == :list))
    end
  end

  defp match({:const, term}, subject, env) do
    kinds = Map.keys(Value.from_term(term))
    match_alternatives(subject, env, fn _ -> false end, &(&1 in kinds))
  end

  defp match({:tuple, patterns}, subject, env) do
    size = length(patterns)

    tag =
      with [{:const, atom} | _] when is_atom(atom) <- patterns,
           do: {:atom, atom},
           else: (_ -> :none)

    {others, matching} = Map.split_with(subject, fn {key, _} -> other_tag?(key, patterns) end)

    with {certainty, env} <-
           match_alternatives(matching, env, &match?({:tuple, ^size, _}, &1), fn _ -> false end) do
      elements =
        for index <- 0..(size - 1)//1, do: Value.project(matching, {:elem, index, size, tag})

      certainty = if others == %{}, do: certainty, else: :maybe
      match_parts(patterns, elements, env, certainty)
    end
  end

  defp match({:cons, head, tail}, subject, env) do
    case subject do
      %{list: {:items, []}} when map_size(subject) == 1 ->
        :no

      %{} ->
        certainty =
          if match?(%{list: {:items, [_ | _]}}, subject) and map_size(subject) == 1,
            do: :yes,
            else: :maybe

        with {_, env} <- match_alternatives(subject, env, fn _ -> false end, &(&1 == :list)) do
          parts = [Value.project(subject, :head), Value.project(subject, :tail)]
          match_parts([head, tail], parts, env, certainty)
        end
    end
  end

  defp match({:map, pairs}, subject, env) do
    with {_, env} <- match_alternatives(subject, env, fn _ -> false end, &(&1 == :map)) do
      {patterns, values} =
        pairs
        |> Enum.map(fn
          {{:const, key}, pattern} -> {pattern, Value.project(subject, {:key, key})}
          {:unknown, pattern} -> {pattern, Value.project(subject, :any)}
        end)
        |> Enum.unzip()

      # A field without a value does not exist.
      if Enum.any?(values, &(&1 == %{})),
        do: :no,
        else: match_parts(patterns, values, env, :maybe)
    end
  end

  defp match({:binary, names}, subject, env) do
    part = Value.join([Value.kind(:integer), Value.kind(:float), Value.kind(:bitstring)])

    with {_, env} <-
           match_alternatives(subject, env, fn _ -> false end, &(&1 == {:kind, :bitstring})),
         do: {:maybe, Enum.into(names, env, &{&1, part})}
  end

  defp match({:record, names}, subject, env) do
    part = Value.widen(subject)
    {:maybe, Enum.into(names, env, &{&1, part})}
  end

  # The part of a value which has the type of a pattern.
  defp matched({:tuple, _}, subject), do: Value.project(subject, {:type, :tuple})
  defp matched({:cons, _, _}, subject), do: Value.project(subject, {:type, :list})
  defp matched({:map, _}, subject), do: Value.project(subject, {:type, :map})
  defp matched(_pattern, subject), do: subject

  defp other_tag?({:tuple, _size, {:atom, tag}}, [{:const, atom} | _]), do: tag != atom
  defp other_tag?(_key, _patterns), do: false

  defp match_parts(patterns, values, env, certainty) do
    case match_all(patterns, values, env) do
      {:yes, env} -> {certainty, env}
      other -> with {:maybe, env} <- other, do: {:maybe, env}
    end
  end

  # Matches if there is an alternative that does. Those with an unknown structure
  # always might.
  defp match_alternatives(subject, env, certain?, possible?) do
    keys = Map.keys(subject)

    cond do
      keys != [] and Enum.all?(keys, certain?) -> {:yes, env}
      Enum.any?(keys, &(certain?.(&1) or possible?.(&1) or unknown?(&1))) -> {:maybe, env}
      true -> :no
    end
  end

  defp unknown?(:opaque), do: true
  defp unknown?({:kind, :data}), do: true
  defp unknown?({:sym, _, _}), do: true
  defp unknown?({:rec, _, _}), do: true
  defp unknown?(_key), do: false
end
