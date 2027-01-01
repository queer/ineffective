defmodule Ineffective.Core do
  @moduledoc """
  Frontend: turns a compiled module into functions in a small intermediate language.

  The input is Core Erlang, rebuilt from the debug info stored in `.beam` files. Elixir and
  Erlang modules look the same at that level: macros are expanded, and `with`, `for`, `cond`
  and friends are gone.

  Lowering also performs *lambda lifting*: every anonymous function becomes a function of its
  own whose first parameters are the variables it captures. The rest of the analysis therefore
  only knows one kind of function.

  Every variable has a name of its own within a function, unlike in Core Erlang. A parameter tested
  by a guard has the same name in the guard and in the body, so what a guard says about its value
  also holds there.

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
      {:case, expr, [{patterns, guard, body}]}     the guard is an expression, see `Ineffective.Guard`
      {:element, index, expr}                      `elem/2` with a literal, zero-based index
      {:put_element, index, size | nil, expr, expr}    `put_elem/3` with such an index
      {:find, key, list}                           `:lists.keyfind/3` for the first element
      {:apply, site, fun, args}
      {:call, site, module, name, args}
      {:primop, site, name, args}                  one of Core Erlang, or `:module_field` for `x.y`
                                                   where `x` could be a module
      {:try, expr, names, body, handler_names, handler}
      {:catch, expr}
      :crash                                       a compiler generated failure

  ## Patterns

      {:var, name}   {:alias, name, pattern}   {:const, term}
      {:tuple, [pattern]}   {:cons, head, tail}   {:map, [{key, pattern}]}
      {:binary, [name]}                            names bound by a binary
      {:record, [name]}                            names bound by a record
  """

  alias Ineffective.Value

  # Records of their own type are new in OTP 29. Older versions have no such nodes.
  @compile {:no_warn_undefined,
            [{:cerl, :record_es, 1}, {:cerl, :record_pair_val, 1}, {:cerl, :record_arg, 1}]}

  @type_checks [
    :is_atom,
    :is_binary,
    :is_bitstring,
    :is_float,
    :is_function,
    :is_integer,
    :is_list,
    :is_map,
    :is_number,
    :is_pid,
    :is_port,
    :is_reference,
    :is_tuple
  ]

  @type id :: {module, name, arity}
  @type name :: atom | {:fn, atom, arity, pos_integer}
  @type site :: {file :: String.t() | nil, line :: non_neg_integer}
  @typedoc """
  The indices of parameters that select a clause by being compared with atoms, of those whose type is
  tested anywhere, and of those passed on to another function, with their position there.

  Types are tested by matching a pattern of some type, or by a check such as `is_list/1`. A parameter
  can also be a key which selects a tuple in a list.
  """
  @type selectors :: %{
          atoms: [non_neg_integer],
          types: [{non_neg_integer, type_test}],
          passed: [{non_neg_integer, id, non_neg_integer}]
        }

  @type type_test :: :checked | {:matched, atom} | :key

  @type function_ir :: %{
          params: [term],
          captures: non_neg_integer,
          selectors: selectors,
          body: tuple | atom,
          site: site
        }

  @doc """
  Lowers all functions of a Core Erlang module.

  `module?` tells whether an atom names one. `field_access` is what `field_access/0` returns.
  """
  @spec lower(:cerl.c_module(), (atom -> boolean), mfa) :: %{id => function_ir}
  def lower(core, module?, field_access) do
    module = core |> :cerl.module_name() |> :cerl.concrete()

    for {var, fun} <- :cerl.module_defs(core), reduce: %{} do
      functions ->
        {name, arity} = :cerl.var_name(var)
        # Labels tell anonymous functions apart. They do not depend on the rest of the module.
        {fun, _} = :cerl_trees.label(fun)

        scope = %{
          module: module,
          function: {name, arity},
          site: {nil, 0},
          letrecs: %{},
          # The sizes of tuples in variables, as far as a pattern tells.
          sizes: %{},
          # What variables are called here, and how often their names were bound, see `bind/2`.
          names: %{},
          bound: %{},
          module?: module?,
          field_access: field_access
        }

        lift({module, name, arity}, [], fun, scope, functions)
    end
  end

  @doc "Separates a function from the sites in it, which change if anything is moved in its file."
  @spec split_sites(function_ir) :: {map, [site]}
  def split_sites(%{site: site, body: body} = function) do
    {body, sites} = split_sites(body, [site])
    {%{function | site: nil, body: body}, sites}
  end

  defp split_sites({kind, _} = expr, sites) when kind in [:value, :const, :var], do: {expr, sites}

  defp split_sites({op, site, target, args}, sites) when op in [:apply, :primop] do
    {[target, args], sites} = split_sites([target, args], [site | sites])
    {{op, nil, target, args}, sites}
  end

  defp split_sites({:call, site, module, name, args}, sites) do
    {[module, name, args], sites} = split_sites([module, name, args], [site | sites])
    {{:call, nil, module, name, args}, sites}
  end

  defp split_sites(exprs, sites) when is_list(exprs),
    do: Enum.map_reduce(exprs, sites, &split_sites/2)

  defp split_sites(expr, sites) when is_tuple(expr) do
    {parts, sites} = expr |> Tuple.to_list() |> split_sites(sites)
    {List.to_tuple(parts), sites}
  end

  defp split_sites(other, sites), do: {other, sites}

  @doc """
  The function which is called in place of the given one after compilation, mostly the same one.

  Returns `nil` if no call is left.
  """
  @spec compiled(mfa) :: mfa | nil
  def compiled({module, name, arity} = id) do
    # Only the compiler knows, so this lets it translate such a call.
    args = Macro.generate_arguments(arity, __MODULE__)
    call = {{:., [], [module, name]}, [], args}
    quoted = {:fn, [], [{:->, [], [args, call]}]}

    {:fun, _, {:clauses, clauses}} = translate(quoted)

    forms = [
      {:attribute, 0, :module, __MODULE__},
      {:attribute, 0, :export, [call: arity]},
      {:function, 0, :call, arity, clauses}
    ]

    {:ok, _, core} = :compile.noenv_forms(forms, [:to_core, :no_spawn_compiler_process])

    {_, function} =
      Enum.find(:cerl.module_defs(core), &(:cerl.var_name(elem(&1, 0)) == {:call, arity}))

    case function |> :cerl.fun_body() |> called(id) do
      # There are expressions for these.
      {:erlang, :element, 2} -> nil
      {:erlang, :setelement, 3} -> nil
      {:lists, :keyfind, 3} -> nil
      called -> called
    end
  end

  @doc "The function which the compiler calls for `x.y` if `x` is no map with such a key."
  @spec field_access :: mfa
  def field_access do
    calls = quote(do: fn x -> x.y end) |> translate() |> remote_calls()
    Enum.find_value(calls, fn {id, args} -> match?([_x, {:atom, _, :y}], args) && id end)
  end

  defp translate(quoted) do
    {form, _warnings} =
      Code.with_diagnostics(fn ->
        quoted |> :elixir.quoted_to_erl(Code.env_for_eval([])) |> elem(0)
      end)

    form
  end

  defp remote_calls({:call, _, {:remote, _, {:atom, _, module}, {:atom, _, name}}, args}),
    do: [{{module, name}, args} | remote_calls(args)]

  defp remote_calls(form) when is_tuple(form), do: form |> Tuple.to_list() |> remote_calls()
  defp remote_calls([form | forms]), do: remote_calls(form) ++ remote_calls(forms)
  defp remote_calls(_other), do: []

  defp called(node, id) do
    case :cerl.type(node) do
      :let ->
        node |> :cerl.let_body() |> called(id)

      :seq ->
        node |> :cerl.seq_body() |> called(id)

      :case ->
        clauses = :cerl.case_clauses(node)
        if Enum.any?(clauses, &(called(:cerl.clause_body(&1), id) == id)), do: id

      :call ->
        {:cerl.concrete(:cerl.call_module(node)), :cerl.concrete(:cerl.call_name(node)),
         :cerl.call_arity(node)}

      _ ->
        nil
    end
  end

  defp lift(id, captures, fun, scope, functions) do
    scope = scope |> at(fun) |> bind(:cerl.fun_vars(fun))
    params = captures ++ names(:cerl.fun_vars(fun), scope)
    {body, functions} = expr(:cerl.fun_body(fun), scope, functions)

    Map.put(functions, id, %{
      params: params,
      captures: length(captures),
      selectors: selectors(params, body),
      body: if(stub?(body), do: :native, else: body),
      site: scope.site
    })
  end

  # Finds out which parameters decide what a function does, as far as that is visible in its body.
  defp selectors(params, body) do
    indices = params |> Enum.with_index() |> Map.new()
    selectors = %{atoms: [], types: [], passed: []}

    selectors =
      with {:case, subject, clauses} <- body do
        atoms =
          for {index, patterns} <- compared(subject, clauses, indices),
              Enum.any?(patterns, &atom?/1),
              do: index

        %{selectors | atoms: atoms}
      else
        _ -> selectors
      end

    body
    |> uses(indices, selectors)
    |> Map.new(fn {kind, found} -> {kind, Enum.uniq(found)} end)
  end

  defp uses({:value, _}, _indices, acc), do: acc

  defp uses({:case, subject, clauses}, indices, acc) do
    compared = compared(subject, clauses, indices)

    types =
      for {index, patterns} <- compared,
          pattern <- patterns,
          type = pattern_type(pattern),
          do: {index, {:matched, type}}

    acc = uses(subject, indices, %{acc | types: types ++ acc.types})

    # A clause gives its own names to what it matches.
    clauses
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {{_patterns, guard, body}, position}, acc ->
      names =
        for {index, patterns} <- compared,
            {:ok, name} <- [bound(Enum.at(patterns, position))],
            into: indices,
            do: {name, index}

      uses([guard, body], names, acc)
    end)
  end

  defp uses({:call, _, {:value, module}, {:value, name}, args}, indices, acc) do
    acc =
      case {Map.keys(module), Map.keys(name), args} do
        {[{:atom, :erlang}], [{:atom, name}], [{:var, var}]}
        when is_map_key(indices, var) and name in @type_checks ->
          update_in(acc.types, &[{indices[var], :checked} | &1])

        {[{:atom, module}], [{:atom, name}], _} ->
          passed(acc, {module, name, length(args)}, args, indices)

        _ ->
          acc
      end

    uses(args, indices, acc)
  end

  defp uses({:find, {:var, key}, list}, indices, acc) when is_map_key(indices, key),
    do: uses(list, indices, update_in(acc.types, &[{indices[key], :key} | &1]))

  defp uses({:apply, _, {:fun, id, captured}, args}, indices, acc),
    do: uses(args, indices, passed(acc, id, Enum.map(captured, &{:var, &1}) ++ args, indices))

  defp uses(ir, indices, acc) when is_tuple(ir), do: uses(Tuple.to_list(ir), indices, acc)

  defp uses(irs, indices, acc) when is_list(irs),
    do: Enum.reduce(irs, acc, &uses(&1, indices, &2))

  defp uses(_other, _indices, acc), do: acc

  defp passed(acc, id, args, indices) do
    passed =
      for {{:var, var}, position} <- Enum.with_index(args),
          is_map_key(indices, var),
          do: {indices[var], id, position}

    update_in(acc.passed, &(passed ++ &1))
  end

  defp bound({:var, name}), do: {:ok, name}
  defp bound({:alias, name, _pattern}), do: {:ok, name}
  defp bound(_pattern), do: :error

  # The parameters which are matched by a `case`, with their patterns.
  defp compared(subject, clauses, indices) do
    subjects = with {:values, subjects} <- subject, do: subjects, else: (_ -> [subject])

    columns = Enum.zip_with(for({patterns, _, _} <- clauses, do: patterns), & &1)

    for {{:var, name}, patterns} <- Enum.zip(subjects, columns),
        is_map_key(indices, name),
        do: {indices[name], patterns}
  end

  defp pattern_type({:var, _}), do: nil
  defp pattern_type({:alias, _, pattern}), do: pattern_type(pattern)
  defp pattern_type({:cons, _, _}), do: :list
  defp pattern_type({:binary, _}), do: :bitstring
  defp pattern_type({:record, _}), do: :tuple
  defp pattern_type({type, _}) when type in [:tuple, :map], do: type

  defp pattern_type({:const, term}),
    do: term |> Value.from_term() |> Map.keys() |> hd() |> Value.type()

  defp atom?({:const, atom}), do: is_atom(atom)
  defp atom?(_pattern), do: false

  # A function which is replaced by native code when it is loaded only raises this error, or is marked
  # by the compiler.
  defp stub?({:seq, {:primop, _, :nif_start, _}, _body}), do: true

  defp stub?({:call, _, {:value, module}, {:value, name}, _}),
    do: is_map_key(module, {:atom, :erlang}) and is_map_key(name, {:atom, :nif_error})

  defp stub?({:let, _, _, body}), do: stub?(body)
  defp stub?({:seq, _, body}), do: stub?(body)

  defp stub?({:case, _, clauses}) do
    {failing, others} = Enum.split_with(clauses, fn {_, _, body} -> failure?(body) end)

    others != [] and length(failing) <= 1 and
      Enum.all?(others, fn {_, _, body} -> stub?(body) end)
  end

  defp stub?(_body), do: false

  defp failure?(body), do: body == :crash or match?({:primop, _, :match_fail, _}, body)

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
        scope = bind(scope, :cerl.let_vars(node))
        {body, acc} = expr(:cerl.let_body(node), scope, acc)
        {{:let, names(:cerl.let_vars(node), scope), arg, body}, acc}

      :seq ->
        {arg, acc} = expr(:cerl.seq_arg(node), scope, acc)
        {body, acc} = expr(:cerl.seq_body(node), scope, acc)
        {{:seq, arg, body}, acc}

      :letrec ->
        letrec(node, scope, acc)

      :case ->
        {arg, acc} = expr(:cerl.case_arg(node), scope, acc)

        {clauses, acc} =
          Enum.map_reduce(:cerl.case_clauses(node), acc, &clause(&1, arg, scope, &2))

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
        body_scope = bind(scope, :cerl.try_vars(node))
        {body, acc} = expr(:cerl.try_body(node), body_scope, acc)
        handler_scope = bind(scope, :cerl.try_evars(node))
        {handler, acc} = expr(:cerl.try_handler(node), handler_scope, acc)

        {{:try, arg, names(:cerl.try_vars(node), body_scope), body,
          names(:cerl.try_evars(node), handler_scope), handler}, acc}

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

  defp variable(name, scope), do: {:var, Map.fetch!(scope.names, name)}

  # A variable may have the name of another one it hides. It gets a different one, as the hidden one
  # can still be used by a function defined before.
  defp bind(scope, vars) do
    for var <- vars, name = :cerl.var_name(var), reduce: scope do
      %{names: names, bound: bound} = scope ->
        count = Map.get(bound, name, 0)
        new = if count == 0, do: name, else: {name, count}
        %{scope | names: Map.put(names, name, new), bound: Map.put(bound, name, count + 1)}
    end
  end

  defp names(vars, scope), do: Enum.map(vars, &Map.fetch!(scope.names, :cerl.var_name(&1)))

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

      {{{:ok, :erlang}, {:ok, :setelement}}, [index, _, _]} ->
        with {:ok, n} when is_integer(n) and n > 0 <- literal(index) do
          [_index, tuple, new] = args
          size = with {:var, name} <- tuple, do: scope.sizes[name], else: (_ -> nil)
          {{:put_element, n - 1, size, tuple, new}, acc}
        else
          _ -> {{:call, scope.site, module, name, args}, acc}
        end

      {{{:ok, :lists}, {:ok, :keyfind}}, [_key, index, _list]} ->
        [key, _index, list] = args

        if literal(index) == {:ok, 1},
          do: {{:find, key, list}, acc},
          else: {{:call, scope.site, module, name, args}, acc}

      {{{:ok, :erlang}, {:ok, :make_fun}}, [fun_module, fun_name, arity]} ->
        with {:ok, arity} when arity in 0..255 <- literal(arity),
             true <- Enum.all?([fun_module, fun_name], &(:cerl.type(&1) in [:literal, :var])) do
          closure(external(node, fun_module, fun_name, arity), scope, acc)
        else
          _ -> {{:call, scope.site, module, name, args}, acc}
        end

      {{{:ok, module}, {:ok, name}}, [_module, _name]}
      when {module, name} == scope.field_access ->
        {{:primop, scope.site, :module_field, args}, acc}

      _ ->
        {{:call, scope.site, module, name, args}, acc}
    end
  end

  # `&module.name/1` is `fn x -> module.name(x) end`. Names of other variables are never negative.
  defp external(node, module, name, arity) do
    vars = for index <- 1..arity//1, do: :cerl.c_var(-index)
    call = :cerl.copy_ann(node, :cerl.c_call(module, name, vars))
    :cerl.copy_ann(node, :cerl.c_fun(vars, call))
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
        [Map.fetch!(scope.names, name)]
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

  # A clause has a name for what it matches, but its guard often uses the one from before. Only the new
  # one is kept, so that everything known about the value is found there.
  defp clause(node, subject, scope, acc) do
    scope = bind(scope, :cerl.clause_vars(node))
    patterns = Enum.map(:cerl.clause_pats(node), &pattern(&1, scope))
    subjects = with {:values, subjects} <- subject, do: subjects, else: (_ -> [subject])
    renamed = renamed(subjects, patterns)

    scope = %{
      scope
      | names: Map.new(scope.names, fn {key, name} -> {key, Map.get(renamed, name, name)} end),
        sizes: Enum.into(sizes(subjects, patterns), scope.sizes)
    }

    {guard, acc} = expr(:cerl.clause_guard(node), scope, acc)
    {body, acc} = expr(:cerl.clause_body(node), scope, acc)
    {{patterns, guard, body}, acc}
  end

  defp renamed(subjects, patterns) do
    for {{:var, name}, pattern} <- Enum.zip(subjects, patterns),
        {:ok, new} <- [bound(pattern)],
        into: %{},
        do: {name, new}
  end

  defp sizes(subjects, patterns) do
    for {subject, pattern} <- Enum.zip(subjects, patterns),
        {:tuple, elements} <- [unalias(pattern)],
        {:ok, name} <- [bound(subject), bound(pattern)],
        do: {name, length(elements)}
  end

  defp unalias({:alias, _name, pattern}), do: unalias(pattern)
  defp unalias(pattern), do: pattern

  defp pattern(node, scope) do
    case :cerl.type(node) do
      :var ->
        variable(:cerl.var_name(node), scope)

      :alias ->
        [name] = names([:cerl.alias_var(node)], scope)
        {:alias, name, pattern(:cerl.alias_pat(node), scope)}

      :literal ->
        constant(:cerl.concrete(node))

      :tuple ->
        {:tuple, Enum.map(:cerl.tuple_es(node), &pattern(&1, scope))}

      :cons ->
        {:cons, pattern(:cerl.cons_hd(node), scope), pattern(:cerl.cons_tl(node), scope)}

      :map ->
        {:map,
         Enum.map(:cerl.map_es(node), &{pattern_key(&1), pattern(:cerl.map_pair_val(&1), scope)})}

      :binary ->
        {:binary, names(:cerl.pat_vars(node), scope)}

      :record ->
        {:record, names(:cerl.pat_vars(node), scope)}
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
