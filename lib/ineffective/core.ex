defmodule Ineffective.Core do
  @moduledoc """
  Frontend: turns a compiled module into functions in a small intermediate language.

  The input is Core Erlang, rebuilt from the debug info stored in `.beam` files. Elixir and
  Erlang modules look the same at that level: macros are expanded, and `with`, `for`, `cond`
  and friends are gone.

  Lowering also performs *lambda lifting*: every anonymous function becomes a function of its
  own whose first parameters are the variables it captures. The rest of the analysis therefore
  only knows one kind of function.

  ## Expressions

      {:value, value}                              a literal
      {:var, name}
      {:tuple | :values, [expr]}
      {:cons, head, tail}
      {:map, base | nil, [{key, expr}]}            a key is {:const, term} or {:expr, expr}
      {:binary | :record, [expr]}
      {:fun, id, captured_names}
      {:let, names, expr, body}
      {:seq, expr, body}
      {:case, expr, [{patterns, always?, body}]}   always? is true if there is no guard
      {:element, index, expr}                      `elem/2` with a literal, zero-based index
      {:apply, site, fun, args}
      {:call, site, module, name, args}
      {:primop, site, name, args}
      {:try, expr, names, body, handler_names, handler}
      {:catch, expr}
      :crash                                       a compiler generated failure

  Guards cannot have effects, so only their presence is recorded.

  ## Patterns

      {:var, name}   {:alias, name, pattern}   {:const, term}
      {:tuple, [pattern]}   {:cons, head, tail}   {:map, [{key, pattern}]}
      {:binary, [name]}                            names bound by a binary
      {:record, [name]}                            names bound by a record
  """

  alias Ineffective.Value

  @type id :: {module, name, arity}
  @type name :: atom | {:fn, atom, arity, pos_integer}
  @type site :: {file :: String.t() | nil, line :: non_neg_integer}
  @type function_ir :: %{
          params: [term],
          captures: non_neg_integer,
          body: tuple | atom,
          site: site
        }

  @doc "Lowers all functions of a Core Erlang module. `module?` tells whether an atom names one."
  @spec lower(:cerl.c_module(), (atom -> boolean)) :: %{id => function_ir}
  def lower(core, module?) do
    module = core |> :cerl.module_name() |> :cerl.concrete()
    {core, _} = :cerl_trees.label(core)

    for {var, fun} <- :cerl.module_defs(core), reduce: %{} do
      functions ->
        {name, arity} = :cerl.var_name(var)

        scope = %{
          module: module,
          function: {name, arity},
          site: {nil, 0},
          letrecs: %{},
          module?: module?
        }

        lift({module, name, arity}, [], fun, scope, functions)
    end
  end

  defp lift(id, captures, fun, scope, functions) do
    scope = at(scope, fun)
    params = captures ++ Enum.map(:cerl.fun_vars(fun), &:cerl.var_name/1)
    {body, functions} = expr(:cerl.fun_body(fun), scope, functions)

    Map.put(functions, id, %{
      params: params,
      captures: length(captures),
      body: body,
      site: scope.site
    })
  end

  # The accumulator of all functions below is the map of lifted functions.

  defp exprs(nodes, scope, acc), do: Enum.map_reduce(nodes, acc, &expr(&1, scope, &2))

  defp expr(node, scope, acc) do
    scope = at(scope, node)

    case :cerl.type(node) do
      :literal ->
        {{:value,
          node |> :cerl.concrete() |> Value.from_term() |> Value.mark_modules(scope.module?)},
         acc}

      :var ->
        {variable(:cerl.var_name(node), scope), acc}

      :values ->
        {es, acc} = exprs(:cerl.values_es(node), scope, acc)
        {{:values, es}, acc}

      :tuple ->
        {es, acc} = exprs(:cerl.tuple_es(node), scope, acc)
        {{:tuple, es}, acc}

      :cons ->
        {head, acc} = expr(:cerl.cons_hd(node), scope, acc)
        {tail, acc} = expr(:cerl.cons_tl(node), scope, acc)
        {{:cons, head, tail}, acc}

      :map ->
        map(node, scope, acc)

      :binary ->
        segments =
          Enum.flat_map(
            :cerl.binary_segments(node),
            &[:cerl.bitstr_val(&1), :cerl.bitstr_size(&1)]
          )

        {es, acc} = exprs(segments, scope, acc)
        {{:binary, es}, acc}

      :record ->
        fields = Enum.map(:cerl.record_es(node), &:cerl.record_pair_val/1)
        {es, acc} = exprs([:cerl.record_arg(node) | fields], scope, acc)
        {{:record, es}, acc}

      :fun ->
        closure(node, scope, acc)

      :let ->
        {arg, acc} = expr(:cerl.let_arg(node), scope, acc)
        {body, acc} = expr(:cerl.let_body(node), scope, acc)
        {{:let, names(:cerl.let_vars(node)), arg, body}, acc}

      :seq ->
        {arg, acc} = expr(:cerl.seq_arg(node), scope, acc)
        {body, acc} = expr(:cerl.seq_body(node), scope, acc)
        {{:seq, arg, body}, acc}

      :letrec ->
        letrec(node, scope, acc)

      :case ->
        {arg, acc} = expr(:cerl.case_arg(node), scope, acc)
        {clauses, acc} = Enum.map_reduce(:cerl.case_clauses(node), acc, &clause(&1, scope, &2))
        {{:case, arg, clauses}, acc}

      :apply ->
        {fun, acc} = expr(:cerl.apply_op(node), scope, acc)
        {args, acc} = exprs(:cerl.apply_args(node), scope, acc)
        {{:apply, scope.site, fun, args}, acc}

      :call ->
        call(node, scope, acc)

      :primop ->
        {args, acc} = exprs(:cerl.primop_args(node), scope, acc)
        {{:primop, scope.site, :cerl.concrete(:cerl.primop_name(node)), args}, acc}

      :try ->
        {arg, acc} = expr(:cerl.try_arg(node), scope, acc)
        {body, acc} = expr(:cerl.try_body(node), scope, acc)
        {handler, acc} = expr(:cerl.try_handler(node), scope, acc)
        vars = names(:cerl.try_vars(node))
        {{:try, arg, vars, body, names(:cerl.try_evars(node)), handler}, acc}

      :catch ->
        {body, acc} = expr(:cerl.catch_body(node), scope, acc)
        {{:catch, body}, acc}
    end
  end

  defp variable({name, arity} = function, scope) do
    case scope.letrecs do
      %{^function => {id, captures}} -> {:fun, id, captures}
      %{} -> {:fun, {scope.module, name, arity}, []}
    end
  end

  defp variable(name, _scope), do: {:var, name}

  defp map(node, scope, acc) do
    {base, acc} =
      case :cerl.map_arg(node) |> :cerl.is_literal() && :cerl.concrete(:cerl.map_arg(node)) do
        empty when empty == %{} -> {nil, acc}
        _ -> expr(:cerl.map_arg(node), scope, acc)
      end

    {pairs, acc} =
      Enum.map_reduce(:cerl.map_es(node), acc, fn pair, acc ->
        {key, acc} = map_key(:cerl.map_pair_key(pair), scope, acc)
        {value, acc} = expr(:cerl.map_pair_val(pair), scope, acc)
        {{key, value}, acc}
      end)

    {{:map, base, pairs}, acc}
  end

  defp map_key(node, scope, acc) do
    if :cerl.is_literal(node) do
      {{:const, :cerl.concrete(node)}, acc}
    else
      {key, acc} = expr(node, scope, acc)
      {{:expr, key}, acc}
    end
  end

  defp call(node, scope, acc) do
    {args, acc} = exprs(:cerl.call_args(node), scope, acc)
    {module, acc} = expr(:cerl.call_module(node), scope, acc)
    {name, acc} = expr(:cerl.call_name(node), scope, acc)
    target = {literal(:cerl.call_module(node)), literal(:cerl.call_name(node))}

    case {target, :cerl.call_args(node)} do
      {{{:ok, :erlang}, {:ok, :error}}, [reason]} ->
        # `raise` expands to a plain call. Generated ones stem from failed `if`, `and`, `x.y`, ...
        if generated?(node) or literal(reason) == {:ok, :cond_clause},
          do: {:crash, acc},
          else: {{:call, scope.site, module, name, args}, acc}

      # Raised by anonymous functions if no clause matches.
      {{{:ok, :erlang}, {:ok, :error}}, [reason, _]} ->
        if literal(reason) == {:ok, :function_clause},
          do: {:crash, acc},
          else: {{:call, scope.site, module, name, args}, acc}

      {{{:ok, :erlang}, {:ok, :element}}, [index, _]} ->
        case literal(index) do
          {:ok, n} when is_integer(n) and n > 0 -> {{:element, n - 1, List.last(args)}, acc}
          _ -> {{:call, scope.site, module, name, args}, acc}
        end

      _ ->
        {{:call, scope.site, module, name, args}, acc}
    end
  end

  defp closure(node, scope, acc) do
    id = lifted_id(node, scope, :cerl.fun_arity(node))
    captures = captures([node], scope)
    id = put_elem(id, 2, elem(id, 2) + length(captures))
    {{:fun, id, captures}, lift(id, captures, node, scope, acc)}
  end

  # The functions of one `letrec` share their captures, as they can refer to each other.
  defp letrec(node, scope, acc) do
    defs = :cerl.letrec_defs(node)
    captures = defs |> Enum.map(&elem(&1, 1)) |> captures(scope)

    letrecs =
      for {var, fun} <- defs, into: scope.letrecs do
        {:cerl.var_name(var),
         {lifted_id(fun, scope, :cerl.fun_arity(fun) + length(captures)), captures}}
      end

    scope = %{scope | letrecs: letrecs}

    acc =
      for {var, fun} <- defs, reduce: acc do
        acc -> lift(elem(letrecs[:cerl.var_name(var)], 0), captures, fun, scope, acc)
      end

    expr(:cerl.letrec_body(node), scope, acc)
  end

  defp lifted_id(fun, %{module: module, function: {name, arity}}, lifted_arity),
    do: {module, {:fn, name, arity, :cerl_trees.get_label(fun)}, lifted_arity}

  # Free variables, including the ones captured by enclosing `letrec` functions in use.
  defp captures(funs, scope) do
    funs
    |> Enum.flat_map(&free_variables/1)
    |> Enum.flat_map(fn
      {_, _} = function ->
        with({_id, captures} <- Map.get(scope.letrecs, function, []), do: captures)

      name ->
        [name]
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # `:cerl_trees` takes all variables in a pattern as bound by it, but keys of maps and sizes of
  # binary segments are only used there. Mentioning them in the body corrects this.
  defp free_variables(fun) do
    fun
    |> then(&:cerl_trees.map(fn node -> mention_used(node, :cerl.type(node)) end, &1))
    |> :cerl_trees.free_variables()
  end

  defp mention_used(node, :clause) do
    used =
      for pattern <- :cerl.clause_pats(node),
          part <- :cerl_trees.fold(&used_in_pattern(&1, :cerl.type(&1), &2), [], pattern),
          do: part

    if used == [] do
      node
    else
      # The patterns still bind what they did before, except for the used variables.
      patterns =
        for pattern <- :cerl.clause_pats(node),
            do: :cerl_trees.map(&drop_used(&1, :cerl.type(&1)), pattern)

      body = :cerl.c_seq(:cerl.c_values(used), :cerl.clause_body(node))
      :cerl.update_c_clause(node, patterns, :cerl.clause_guard(node), body)
    end
  end

  defp mention_used(node, _type), do: node

  defp used_in_pattern(node, :map_pair, acc), do: [:cerl.map_pair_key(node) | acc]
  defp used_in_pattern(node, :bitstr, acc), do: [:cerl.bitstr_size(node) | acc]
  defp used_in_pattern(_node, _type, acc), do: acc

  defp drop_used(node, :map_pair),
    do: :cerl.c_map_pair_exact(:cerl.c_nil(), :cerl.map_pair_val(node))

  defp drop_used(node, :bitstr), do: :cerl.bitstr_val(node)
  defp drop_used(node, :binary), do: :cerl.make_list(:cerl.binary_segments(node))
  defp drop_used(node, _type), do: node

  defp clause(node, scope, acc) do
    guard = :cerl.clause_guard(node)
    {body, acc} = expr(:cerl.clause_body(node), scope, acc)
    {{Enum.map(:cerl.clause_pats(node), &pattern/1), literal(guard) == {:ok, true}, body}, acc}
  end

  defp pattern(node) do
    case :cerl.type(node) do
      :var ->
        {:var, :cerl.var_name(node)}

      :alias ->
        {:alias, :cerl.var_name(:cerl.alias_var(node)), pattern(:cerl.alias_pat(node))}

      :literal ->
        constant(:cerl.concrete(node))

      :tuple ->
        {:tuple, Enum.map(:cerl.tuple_es(node), &pattern/1)}

      :cons ->
        {:cons, pattern(:cerl.cons_hd(node)), pattern(:cerl.cons_tl(node))}

      :map ->
        {:map, Enum.map(:cerl.map_es(node), &{pattern_key(&1), pattern(:cerl.map_pair_val(&1))})}

      :binary ->
        {:binary, names(:cerl_trees.variables(node))}

      :record ->
        {:record, names(:cerl_trees.variables(node))}
    end
  end

  defp pattern_key(pair) do
    case literal(:cerl.map_pair_key(pair)) do
      {:ok, term} -> {:const, term}
      :error -> :unknown
    end
  end

  defp constant(term) when is_tuple(term),
    do: {:tuple, term |> Tuple.to_list() |> Enum.map(&constant/1)}

  defp constant([head | tail]), do: {:cons, constant(head), constant(tail)}
  defp constant(term), do: {:const, term}

  defp literal(node) do
    if :cerl.is_literal(node), do: {:ok, :cerl.concrete(node)}, else: :error
  end

  defp names(vars), do: Enum.map(vars, &if(is_tuple(&1), do: :cerl.var_name(&1), else: &1))

  defp generated?(node), do: :compiler_generated in :cerl.get_ann(node)

  defp annotation(node, key, default) do
    Enum.find_value(:cerl.get_ann(node), default, fn
      {^key, value} -> value
      _ -> nil
    end)
  end

  # Not every node has a position, in which case the one of its parent is used.
  defp at(scope, node) do
    {file, line} = scope.site

    line =
      Enum.find_value(:cerl.get_ann(node), line, fn
        {line, column} when is_integer(line) and is_integer(column) and line > 0 -> line
        line when is_integer(line) and line > 0 -> line
        _ -> nil
      end)

    case annotation(node, :file, nil) do
      nil -> %{scope | site: {file, line}}
      file -> %{scope | site: {List.to_string(file), line}}
    end
  end
end
