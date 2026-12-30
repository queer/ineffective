defmodule Ineffective.Call do
  @moduledoc """
  Resolves calls.

  Every call has an operation and a list of arguments, the first of which decides what is called:

      :apply                    [fun | args]           fun.(args)
      {:remote, name}           [module | args]        module.name(args)
      {:callback, name}         [module | args]        the same, but unknown modules are pure
      :apply_mfa                [module, name, list]   apply(module, name, list)
      {:apply_name, module}     [name, list]           the same, with a known module
      {:dispatch, protocol, f}  [term | args]          protocol.f(term, args)
      {:dispatch_struct, protocol, f}  [struct_name | all_args]
      {:callbacks, behaviour}   [module]               any callback of a module
      :start_children           [result]               children in the result of a supervisor's `init`
      :start_child              [spec]                 the function that starts a child
      :reach                    [opaque]               any function reachable through a value
      :reach_known              []                     the same, but unknown data has no functions

  The first argument is processed one alternative at a time. Where it is known, the call is
  resolved. Where it depends on a parameter, the call becomes a latent effect with a symbolic
  result, to be run again once `invoke/3` replaces the parameter by an actual argument. This is
  how a single summary of a function serves all of its callers.

  ## State

  All functions take and return a state, which collects what the evaluated function depends on.
  Everything else about it is read-only. In particular, summaries do not change while a function is
  evaluated; see `Ineffective.Solver`.
  """

  alias Ineffective.{Beam, Declaration, Effects, Primitive, Spec, Trusted, Value}

  defstruct [
    :beam,
    :summaries,
    # The module of the evaluated function.
    :module,
    assumed: %{},
    declared: %{},
    depends: MapSet.new(),
    # Outcomes of resolved calls, calls being resolved, and preliminary ones to start from.
    memo: %{},
    active: %{},
    partial: %{},
    # The active calls that were reentered, and whether an outcome has changed since they were used.
    reentered: MapSet.new(),
    unstable?: false,
    widen?: false,
    # The number of calls made, and arguments shared by all calls of an operation if there are many.
    runs: 0,
    shared: %{},
    depth: 0
  ]

  @type t :: %__MODULE__{}
  @type summary :: %{effects: Effects.t(), value: Value.t()}
  @type outcome :: {Effects.t(), Value.t(), t}

  # How many calls passed as arguments may be nested while resolving a single call.
  @max_depth 16

  # How often a function may be called by itself, by means of callbacks, before its arguments are
  # simplified.
  @max_nested 2

  # The same happens after this many calls in a single function.
  @max_runs 100

  # Simplified arguments may still differ in what can be reached through them, in thousands of ways.
  # After this many calls, those of the same operation share their arguments.
  @max_simplified_runs 1000

  # How many different values one kind of latent effect may depend on, and how many latent effects
  # there may be in total.
  @max_latent 8
  @max_latent_total 32

  # How often a recursive value is unfolded before it is widened.
  @max_unfold 8

  # The parameters of a reach summary: whatever a function is given, and whatever it captured.
  @given 0
  @captured 1

  # The site of a call is only known to its caller, which fills it in with `locate/2`.
  @here :here

  @doc "Sets the site of the outermost call in the origins of effects."
  def locate(effects, site) do
    Effects.map_origins(effects, fn
      [{@here, callee} | rest] -> [{site, callee} | rest]
      origin -> origin
    end)
  end

  @doc """
  Runs an operation.

  A callback may lead back to a call that is being resolved. Such calls are solved as a fixpoint:
  the call reentered first is repeated, using the outcomes so far, until nothing changes anymore.
  """
  @spec run(t, Effects.op(), [Value.t()]) :: outcome
  def run(state, op, args) do
    {args, state} = simplify(state, op, args)
    key = {op, args}

    case state do
      %{memo: %{^key => {effects, value}}} ->
        {effects, value, state}

      %{active: %{^key => {effects, value}}} ->
        {effects, value, update_in(state.reentered, &MapSet.put(&1, key))}

      %{} ->
        previous = Map.get(state.partial, key, {Effects.none(), Value.none()})
        {effects, value, finished} = run(state, key, previous, @max_unfold)
        {effects, value, %{finished | widen?: state.widen?}}
    end
  end

  # Arguments may get larger with every nested call of the same function. Simplifying them makes the
  # calls equal at some point. Enumerating a list while enumerating another one is no such case.
  defp simplify(state, op, [head | _] = args) do
    nested =
      Enum.count(state.active, fn {{active_op, [active_head | _]}, _} ->
        active_op == op and
          Enum.any?(head, fn {key, _} ->
            key not in [:list, :map] and is_map_key(active_head, key)
          end)
      end)

    cond do
      state.runs >= @max_simplified_runs ->
        args = Enum.map(args, &Value.flatten/1)
        key = {op, length(args)}
        shared = Enum.zip_with(args, Map.get(state.shared, key, args), &Value.join/2)
        {shared, put_in(state.shared[key], shared)}

      nested < @max_nested and state.runs < @max_runs ->
        {args, state}

      true ->
        {Enum.map(args, &Value.normalize(&1, 1)), state}
    end
  end

  defp run(state, {op, [head | args]} = key, previous, steps) do
    state = %{state | widen?: state.widen? or steps <= 0}

    started = %{
      state
      | active: Map.put(state.active, key, previous),
        runs: state.runs + 1,
        reentered: MapSet.new(),
        unstable?: false
    }

    {effects, value, finished} =
      each(started, head, fn alternative, state -> resolve(state, op, alternative, args) end)

    outcome = extend(previous, {effects, value}, state.widen?)
    unstable? = finished.unstable? or (key in finished.reentered and outcome != previous)
    outer = MapSet.delete(finished.reentered, key)

    if unstable? and MapSet.size(outer) == 0 do
      # Everything remembered since `started` relied on preliminary outcomes.
      partial = Map.put(finished.partial, key, outcome)

      state = %{
        state
        | partial: partial,
          depends: finished.depends,
          runs: finished.runs,
          shared: finished.shared
      }

      run(state, key, outcome, steps - 1)
    else
      {effects, value} = outcome

      # If this call depends on an outer one, that one takes care of repeating it.
      {effects, value,
       %{
         finished
         | active: state.active,
           reentered: MapSet.union(state.reentered, outer),
           unstable?: state.unstable? or unstable?,
           memo: Map.put(finished.memo, key, outcome),
           partial: Map.put(finished.partial, key, outcome)
       }}
    end
  end

  defp extend({previous_effects, previous_value}, {effects, value}, widen?) do
    value = previous_value |> Value.join(value) |> Value.normalize()
    {Effects.join(previous_effects, effects), if(widen?, do: Value.flatten(value), else: value)}
  end

  # Runs `fun` for all elements and joins the outcomes.
  defp each(state, enumerable, fun) do
    Enum.reduce(enumerable, {Effects.none(), Value.none(), state}, fn element,
                                                                      {effects, value, state} ->
      {more_effects, more_value, state} = fun.(element, state)
      {Effects.join(effects, more_effects), Value.join(value, more_value), state}
    end)
  end

  defp nothing(state), do: {Effects.none(), Value.none(), state}

  @doc "The outcome of a call nothing is known about."
  def unknown(state, reason) do
    {Effects.label(:dynamic, [{@here, {:unknown, reason}}]), Value.opaque([:dynamic]), state}
  end

  # The type of a symbolic value may be known, although not its parts.
  defp resolve(
         state,
         {:dispatch, protocol, name},
         {{:sym, _, [{:type, type} | _]} = key, payload},
         args
       )
       when type in [:list, :tuple],
       do: dispatch(state, protocol, type_module(key), name, [%{key => payload} | args])

  # An operation on a symbolic value stays latent.
  defp resolve(state, op, {{:sym, _, _}, _} = alternative, args) do
    head = Map.new([alternative])
    args = Enum.map(args, &Value.normalize/1)
    effects = Effects.latent(op, head, args, [{@here, {:latent, op}}])
    {effects, symbolic_result(state, op, head, args), state}
  end

  # Caught exceptions also have an opaque alternative. This one only serves to recognize them.
  defp resolve(state, _op, {{:caught, _, _}, _}, _args), do: nothing(state)

  defp resolve(state, {:dispatch, protocol, name}, {{:kind, :data}, []}, args),
    do: dispatch_any(state, protocol, name, [Value.kind(:data) | args])

  defp resolve(state, {:dispatch_struct, protocol, name}, {{:kind, :data}, []}, args),
    do: dispatch_any(state, protocol, name, args)

  # Assumed not to happen, but whatever follows is still of interest.
  defp resolve(state, _op, {{:kind, :data}, []}, _args),
    do: {Effects.none(), Value.kind(:data), state}

  defp resolve(state, :apply, {{:fun, id} = key, captured}, args) do
    # The function may be captured by itself.
    recursive = %{key => %{key => captured}}
    {captured, state} = Enum.map_reduce(captured, state, &substitute(&1, [], recursive, &2))

    if elem(id, 2) == length(captured) + length(args),
      do: invoke(state, id, captured ++ args),
      else: nothing(state)
  end

  defp resolve(state, :apply, {:opaque, capabilities}, args),
    do: reach(state, capabilities, Value.capabilities({:values, args}))

  defp resolve(state, :reach, {:opaque, capabilities}, [available]),
    do: reach(state, capabilities, Value.capabilities(available))

  defp resolve(state, :reach_known, {:opaque, capabilities}, []),
    do: reach_known(state, capabilities)

  defp resolve(state, op, {:opaque, capabilities}, args)
       when op == :apply_mfa or elem(op, 0) in [:remote, :callbacks],
       do: any_module(state, op, capabilities, args)

  defp resolve(state, {:remote, name}, {{:atom, module}, _}, args) do
    if data?(state, module),
      do: nothing(state),
      else: remote(state, module, name, args)
  end

  defp resolve(state, {:remote, _} = op, {{:kind, :atom}, _}, args),
    do: unknown_module(state, op, args)

  defp resolve(state, {:remote, _}, _alternative, _args), do: nothing(state)

  # See `Ineffective.Trusted.assumes_pure_callbacks?/1`.
  defp resolve(state, {:callback, _}, {key, _}, args) when key in [:opaque, {:kind, :atom}],
    do: {Effects.none(), Value.widen({:values, args}), state}

  defp resolve(state, {:callback, name}, {key, payload}, args),
    do: run(state, {:remote, name}, [%{key => payload} | args])

  defp resolve(state, :apply_mfa, {{:atom, module}, _}, args),
    do: run(state, {:apply_name, module}, args)

  defp resolve(state, :apply_mfa, {{:kind, :atom}, _}, args),
    do: unknown_module(state, :apply_mfa, args)

  defp resolve(state, :apply_mfa, _alternative, _args), do: nothing(state)

  defp resolve(state, {:apply_name, module}, {{:atom, name}, _}, [args]),
    do: apply_list(state, module, name, args)

  # `apply(__MODULE__, action, [conn, params])` can call any exported function with two arguments.
  # In Elixir and OTP, that would be too many to be of use.
  defp resolve(state, {:apply_name, module} = op, {key, _}, [args])
       when key in [:opaque, {:kind, :atom}] do
    cond do
      data?(state, module) ->
        nothing(state)

      Beam.standard?(state.beam, module) or not Beam.readable?(state.beam, module) ->
        unknown(state, op)

      true ->
        names = state.beam |> Beam.exports(module) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
        each(state, names, &apply_list(&2, module, &1, args))
    end
  end

  defp resolve(state, {:dispatch, protocol, name}, alternative, args) do
    all_args = [Map.new([alternative]) | args]

    case alternative do
      {:map, {%{__struct__: struct}, _}} when struct != %{} ->
        run(state, {:dispatch_struct, protocol, name}, [struct | all_args])

      {:opaque, _} ->
        dispatch_any(state, protocol, name, all_args)

      _ ->
        dispatch(state, protocol, type_module(elem(alternative, 0)), name, all_args)
    end
  end

  # `Value.join/2` uses `nil` for maps that are no structs.
  defp resolve(state, {:dispatch_struct, protocol, name}, {{:atom, nil}, []}, args),
    do: dispatch(state, protocol, Map, name, args)

  defp resolve(state, {:dispatch_struct, protocol, name}, {{:atom, struct}, _}, args),
    do: dispatch(state, protocol, struct, name, args)

  defp resolve(state, {:dispatch_struct, protocol, name}, alternative, args)
       when elem(alternative, 0) in [:opaque, {:kind, :atom}],
       do: dispatch_any(state, protocol, name, args)

  # Not a struct name. This is a map which happens to have such a field, and cannot dispatch.
  defp resolve(state, {:dispatch_struct, _, _}, _alternative, _args), do: nothing(state)

  defp resolve(state, {:callbacks, behaviour}, {{:atom, module}, _}, _args) do
    if Beam.readable?(state.beam, module) do
      callbacks =
        for {name, arity} <- callbacks(behaviour, Beam.exports(state.beam, module)),
            do: {module, name, arity}

      # They are called with messages and the state of the process, which could be anything.
      each(state, callbacks, fn {_, _, arity} = id, state ->
        invoke(state, id, List.duplicate(Value.opaque([:dynamic]), arity))
      end)
    else
      unknown(state, {:module, module})
    end
  end

  defp resolve(state, {:callbacks, _} = op, {{:kind, :atom}, _}, _args), do: unknown(state, op)

  # `{:ok, {flags, children}}`
  defp resolve(state, :start_children, result, []) do
    children = Value.follow(Map.new([result]), [:head, {:elem, 1}, {:elem, 1}])
    run(state, :start_child, [children])
  end

  # Arguments for the function that was given when starting the supervisor.
  defp resolve(state, :start_child, {:list, _}, []), do: unknown(state, :child)

  # The specification of a child is a map, or a tuple with the function in the same place.
  defp resolve(state, :start_child, {key, _} = spec, []) do
    selector = if Value.type(key) == :tuple, do: {:elem, 1}, else: {:key, :start}
    start = Value.project(Map.new([spec]), selector)
    run(state, :apply_mfa, for(i <- 0..2, do: Value.project(start, {:elem, i})))
  end

  # Calling something else fails.
  defp resolve(state, _op, _alternative, _args), do: nothing(state)

  # `String.Chars.to_string/1` returns a string, no matter for what.
  defp symbolic_result(state, {:dispatch, protocol, name} = op, head, args) do
    with true <- Beam.standard?(state.beam, protocol),
         {:ok, value} <- Spec.primitive_result(state.beam, {protocol, name, length(args) + 1}) do
      value
    else
      _ -> Value.result(op, head, args)
    end
  end

  defp symbolic_result(_state, op, head, args), do: Value.result(op, head, args)

  defp callbacks(:gen, exports),
    do: Enum.uniq(callbacks(:gen_server, exports) ++ callbacks(:gen_statem, exports))

  # The states of a state machine may be functions with three arguments.
  defp callbacks(:gen_statem, exports) do
    callbacks = :gen_statem.behaviour_info(:callbacks)

    if {:callback_mode, 0} in exports,
      do: Enum.filter(exports, &(&1 in callbacks or elem(&1, 1) == 3)),
      else: []
  end

  defp callbacks(behaviour, exports),
    do: Enum.filter(exports, &(&1 in behaviour.behaviour_info(:callbacks)))

  # Which modules a value contains is known unless it comes from somewhere else. With several modules
  # and an unknown name, there would be too many functions to consider.
  defp any_module(state, op, capabilities, args) do
    if :dynamic in capabilities or :atom in capabilities or
         (op == :apply_mfa and unknown_name?(hd(args))) do
      unknown_module(state, op, args)
    else
      modules =
        Enum.flat_map(capabilities, fn
          {kind, module} when kind in [:module, :struct] ->
            if callable?(state, op, module, length(args)), do: [Value.atom(module)], else: []

          {:param, index} ->
            [Value.merge_symbols(Value.param(index))]

          {:fun, _} ->
            []
        end)

      {effects, value, state} = each(state, Enum.uniq(modules), &run(&2, op, [&1 | args]))
      # Whatever follows is still of interest if there is none.
      {effects, Value.join(value, Value.kind(:data)), state}
    end
  end

  defp unknown_name?(name), do: is_map_key(name, :opaque) or is_map_key(name, {:kind, :atom})

  defp callable?(state, {:remote, name}, module, arity) do
    not Beam.readable?(state.beam, module) or
      Beam.exported?(state.beam, {module, name, arity}) or
      Beam.exported?(state.beam, {module, :"$handle_undefined_function", 2})
  end

  defp callable?(_state, _op, _module, _arity), do: true

  # What `defstruct` generates is the same for all structs, but for the default values.
  defp unknown_module(state, {:remote, :__struct__}, args) when length(args) in 0..1 do
    {effects, value, state} = remote(state, Time, :__struct__, args)
    {effects, Value.widen(Value.join(value, Value.opaque([:dynamic]))), state}
  end

  # Functions like `__schema__/1` are generated, and only exist in modules of a certain kind. As all
  # code is known when checking, the module is one of these.
  defp unknown_module(state, {:remote, name}, args) when name != :__info__ do
    arity = length(args)
    generated? = String.starts_with?(Atom.to_string(name), "__")
    exporters = if generated?, do: Beam.exporters(state.beam, name), else: %{}

    case for {module, arities} <- exporters, arity in arities, do: module do
      [] -> unknown(state, {:remote, name, arity})
      modules -> each(state, modules, &remote(&2, &1, name, args))
    end
  end

  defp unknown_module(state, op, _args), do: unknown(state, op)

  defp apply_list(state, module, name, args) do
    each(state, args, fn
      {:list, {:items, items}}, state ->
        remote(state, module, name, items)

      {key, _} = alternative, state when key in [:list, :opaque] or elem(key, 0) == :sym ->
        # The number of arguments is unknown, so consider all functions with that name.
        element = Value.elements(Map.new([alternative]))

        if Beam.readable?(state.beam, module) do
          arities = for {^name, arity} <- Beam.exports(state.beam, module), do: arity
          each(state, arities, &remote(&2, module, name, List.duplicate(element, &1)))
        else
          unknown(state, {:module, module})
        end

      _alternative, state ->
        nothing(state)
    end)
  end

  # Atoms like `:name` are usually data. If there is no such module, calling it can only fail. An
  # alias is different: it names a module, which may be missing for other reasons.
  defp data?(state, atom) do
    not (Beam.exists?(state.beam, atom) or
           Enum.any?(state.assumed, fn {key, _} -> key == atom or match?({^atom, _, _}, key) end) or
           String.starts_with?(Atom.to_string(atom), "Elixir."))
  end

  @doc "Calls a function given by its name."
  @spec remote(t, module, atom, [Value.t()]) :: outcome
  def remote(state, module, name, args) do
    id = {module, name, length(args)}

    cond do
      Trusted.not_module?(module) ->
        nothing(state)

      assumed(state, id) != nil or Primitive.primitive?(id) ->
        invoke(state, id, args)

      not Beam.readable?(state.beam, module) ->
        state |> unknown({:module, module}) |> declare(id)

      not Beam.exported?(state.beam, id) ->
        if Beam.exported?(state.beam, {module, :"$handle_undefined_function", 2}),
          do: unknown(state, id),
          else: nothing(state)

      Trusted.get(id) == nil and Beam.protocol_function?(state.beam, id) ->
        state |> run({:dispatch, module, name}, args) |> declare(id)

      true ->
        invoke(state, id, args)
    end
  end

  defp assumed(state, {module, _, _} = id), do: state.assumed[id] || state.assumed[module]

  ## Protocols

  @types %{
    atom: Atom,
    bitstring: BitString,
    float: Float,
    fun: Function,
    integer: Integer,
    list: List,
    map: Map,
    pid: PID,
    port: Port,
    reference: Reference,
    tuple: Tuple
  }

  # The name of a type in implementations of protocols.
  defp type_module(key), do: @types[Value.type(key)]

  defp dispatch(state, protocol, type, name, args) do
    implementation = Module.concat(protocol, type)

    cond do
      implementation in Beam.implementations(state.beam, protocol) ->
        remote(state, implementation, name, args)

      Beam.fallback_to_any?(state.beam, protocol) ->
        remote(state, Module.concat(protocol, Any), name, args)

      true ->
        nothing(state)
    end
  end

  # All code is known when checking, and so are all implementations. Data of unknown origin is
  # assumed to be a plain collection where one is expected, and not to contain functions or modules to
  # be called. Otherwise, `Enum.map/2` could do anything if there is a library with lazy streams.
  #
  # What is part of a parameter can be determined by the caller.
  defp dispatch_any(state, protocol, name, [term | args]) do
    capabilities =
      term |> Value.capabilities() |> MapSet.difference(MapSet.new([:dynamic, :atom]))

    parameters = for {:param, index} <- capabilities, do: Value.param(index)

    data =
      if MapSet.size(capabilities) == 0,
        do: Value.kind(:data),
        else: Value.join(Value.kind(:data), Value.opaque(capabilities))

    implementations =
      state.beam
      |> Beam.implementations(protocol)
      |> Enum.filter(&relevant?(state.beam, protocol, name, capabilities, &1))

    each(state, parameters ++ implementations, fn
      %{} = parameter, state ->
        run(state, {:dispatch, protocol, name}, [Value.merge_symbols(parameter) | args])

      implementation, state ->
        remote(state, implementation, name, [data | args])
    end)
  end

  defp relevant?(beam, protocol, name, capabilities, implementation) do
    representative = Trusted.representative(protocol, name)

    cond do
      implementation in structs(protocol, Trusted.eager_streams()) ->
        false

      implementation in structs(protocol, [Function, Stream]) ->
        Enum.any?(capabilities, &match?({:fun, _}, &1))

      Beam.standard?(beam, implementation) ->
        representative in [nil, implementation]

      Trusted.collection?(protocol) ->
        implementation in structs(protocol, for({:struct, struct} <- capabilities, do: struct))

      true ->
        true
    end
  end

  defp structs(protocol, types), do: Enum.map(types, &Module.concat(protocol, &1))

  ## Reachable functions

  # Calls any of the `callable` functions, any number of times, with whatever is `given`. What is merely
  # given is only called if one of these functions calls something it is given.
  defp reach(state, callable, given) do
    key = {:reach, callable, given}

    case state.memo do
      %{^key => {effects, value}} ->
        {effects, value, state}

      %{} ->
        {effects, value, state} = run_reach(state, callable, given)
        {effects, value, put_in(state.memo[key], {effects, value})}
    end
  end

  # Whatever is passed to a built-in function that may call it, or send it to a process that does. This
  # is mostly data, which would be `:dynamic` if anything unknown was taken for a function.
  defp reach_known(state, capabilities) do
    {parameters, known} =
      capabilities |> MapSet.delete(:dynamic) |> Enum.split_with(&match?({:param, _}, &1))

    {effects, value, state} = reach(state, MapSet.new(known), MapSet.new())
    origin = [{@here, {:latent, :reach}}]

    effects =
      for {:param, index} <- parameters, reduce: effects do
        effects ->
          Effects.join(effects, Effects.latent(:reach_known, Value.param(index), [], origin))
      end

    {effects, value, state}
  end

  defp run_reach(state, callable, given) do
    closure = %{
      captured: callable,
      callable: callable,
      given: given,
      called: %{},
      effects: Effects.none()
    }

    {closure, state} = close_reach(state, closure)
    value = Value.opaque(available(closure))

    effects =
      for {_, effects} <- closure.called, reduce: closure.effects do
        all -> Effects.join(all, %{effects | latent: %{}})
      end

    {effects, state} =
      Enum.reduce(closure.callable, {effects, state}, fn
        {:param, index}, {effects, state} ->
          origin = [{@here, {:latent, :reach}}]
          latent = Effects.latent(:reach, Value.param(index), [value], origin)
          {Effects.join(effects, latent), state}

        :dynamic, {effects, state} ->
          {unknown, _value, state} = unknown(state, :value)
          {Effects.join(effects, unknown), state}

        _capability, acc ->
          acc
      end)

    {effects, value, state}
  end

  defp available(closure), do: MapSet.union(closure.captured, closure.given)

  # Collects the functions that are called, and everything they return or pass on.
  defp close_reach(state, closure) do
    {closure, state} = call_all(state, closure)
    {next, state} = run_latent(state, closure)
    if next.given == closure.given, do: {next, state}, else: close_reach(state, next)
  end

  # Calls functions until there are no others to call.
  defp call_all(state, closure) do
    called = for {:fun, id} <- closure.callable, not is_map_key(closure.called, id), do: id

    {next, state} =
      Enum.reduce(called, {closure, state}, fn id, {closure, state} ->
        {summary, state} = summary(state, {:reach, id})

        [returned, passed_on] =
          for index <- 0..1, do: Value.capabilities(Value.project(summary.value, {:elem, index}))

        {%{
           closure
           | called: Map.put(closure.called, id, summary.effects),
             callable: MapSet.union(closure.callable, returned),
             given: closure.given |> MapSet.union(returned) |> MapSet.union(passed_on)
         }, state}
      end)

    uses =
      for {id, effects} <- next.called, {{op, head, _}, _} <- effects.latent, uniq: true do
        # All that is captured is called anyway, unless another function created this one.
        captured? = head == Value.param(@captured) and not created?(next, id)
        use = use_of_available(op)
        if use == :anything and captured?, do: :nothing, else: use
      end

    next =
      update_in(next.callable, &MapSet.union(&1, called_available(state.beam, uses, next)))

    if next.callable == closure.callable, do: {next, state}, else: call_all(state, next)
  end

  # What a function captured is found in the same value. If it was created by another function, it may
  # also have captured something that one was given.
  defp created?(closure, id), do: {:fun, id} in closure.given

  # Runs calls which depend on something captured or given in another way.
  defp run_latent(state, closure) do
    given = Value.opaque(available(closure))
    captured = Value.opaque(closure.captured)

    {created, others} = Enum.split_with(closure.called, fn {id, _} -> created?(closure, id) end)

    for {functions, args} <- [{created, [given, given]}, {others, [given, captured]}],
        latent <- latent(functions),
        reduce: {closure, state} do
      {closure, state} ->
        {effects, value, state} = instantiate_latent(state, latent, args)

        {%{
           closure
           | effects: Effects.join(closure.effects, effects),
             given: MapSet.union(closure.given, Value.capabilities(value))
         }, state}
    end
  end

  defp latent(functions) do
    for {_, effects} <- functions, reduce: %{} do
      latent ->
        used =
          Map.filter(effects.latent, fn {{op, _, _}, _} -> use_of_available(op) == :other end)

        Effects.join(%{labels: %{}, latent: latent}, %{labels: %{}, latent: used}).latent
    end
  end

  # What is known about the available functions: those in streams are called by enumerating these,
  # but unknown data is not assumed to be a stream.
  defp called_available(beam, uses, closure) do
    available = available(closure)

    cond do
      :anything in uses ->
        MapSet.union(available, collections(beam, available))

      :known in uses ->
        available |> MapSet.delete(:dynamic) |> MapSet.union(collections(beam, available))

      true ->
        MapSet.new()
    end
  end

  defp collections(beam, available) do
    for {:struct, struct} <- available,
        function <- collection(beam, struct),
        into: MapSet.new(),
        do: {:fun, function}
  end

  # The functions which implement a protocol for collections, if a struct is not a standard one.
  defp collection(beam, struct) do
    Beam.memoize(beam, {:collection, struct}, fn ->
      for protocol <- [Enumerable, Collectable],
          implementation = Module.concat(protocol, struct),
          not Beam.standard?(beam, implementation),
          Beam.exists?(beam, implementation),
          {name, arity} <- Beam.exports(beam, implementation),
          {name, arity} in protocol.__protocol__(:functions),
          do: {implementation, name, arity}
    end)
  end

  @doc """
  Computes the summary of `{:reach, id}`: calling a function with nothing known about its arguments
  and captured variables. Parameter #{@given} stands for the former, #{@captured} for the latter.

  The value is a tuple of everything the function returns, and everything it passes on. A value which
  is only known by its capabilities could be the result of one of these functions. This is why
  calling it also calls what they return, and why their number of parameters does not matter.
  """
  @spec reach_summary(t, Ineffective.Core.id()) :: outcome
  def reach_summary(state, {_, _, arity} = id) do
    captures = with(%{captures: count} <- Beam.function(state.beam, id), do: count) || 0

    args =
      List.duplicate(Value.opaque([{:param, @captured}]), captures) ++
        List.duplicate(Value.opaque([{:param, @given}]), arity - captures)

    {effects, value, state} = invoke(state, id, args)

    passed_on = for {_key, {args, _origin}} <- effects.latent, arg <- args, do: arg

    [returned, passed_on] =
      for value <- [value, {:values, passed_on}] do
        value
        |> Value.capabilities()
        |> MapSet.difference(MapSet.new([{:param, @given}, {:param, @captured}]))
        |> Value.opaque()
      end

    latent =
      for {{op, head, _} = key, {args, origin}} <- effects.latent, into: %{} do
        if use_of_available(op) == :other,
          do: {key, {Enum.map(args, &Value.widen/1), origin}},
          else: {{op, used(head), []}, {[], origin}}
      end

    {%{effects | latent: latent}, Value.tuple([returned, passed_on]), state}
  end

  # Results of what is captured or given may be anything.
  defp used(head), do: if(head == Value.param(@captured), do: head, else: Value.param(@given))

  defp use_of_available(op) when op in [:apply, :reach], do: :anything
  defp use_of_available(:reach_known), do: :known

  # Other protocol implementations are part of the summary, see `dispatch_any/4`.
  defp use_of_available({op, protocol, _name}) when op in [:dispatch, :dispatch_struct],
    do: if(Trusted.collection?(protocol), do: :known, else: :nothing)

  defp use_of_available(_op), do: :other

  ## Invocation

  @doc "Calls a known function."
  @spec invoke(t, Ineffective.Core.id(), [Value.t()]) :: outcome
  def invoke(state, {module, name, _} = id, args) do
    assumed = assumed(state, id)

    cond do
      assumed != nil ->
        declare({labels(assumed, id), Value.widen({:values, args}), state}, id)

      Primitive.primitive?(id) ->
        state |> Primitive.call(id, args) |> declare(id)

      entry = Trusted.get(id) ->
        state |> trusted(id, entry, args) |> declare(id)

      # Looks for modules at run time, until the protocol is consolidated.
      name == :impl_for and Beam.protocol?(state.beam, module) ->
        implementations = Beam.implementations(state.beam, module)
        {Effects.none(), Value.join(Enum.map([nil | implementations], &Value.atom/1)), state}

      Beam.function?(state.beam, id) ->
        {summary, state} = summary(state, id)
        instantiate(state, id, summary, args)

      true ->
        unknown(state, {:module, module})
    end
  end

  # Adds declared effects to a function without a summary, which would have them already.
  defp declare({effects, value, state}, id) do
    declaration = Declaration.get(state.declared, state.beam, id)
    {Declaration.apply_to(effects, declaration, [{@here, id}]), value, state}
  end

  @doc "The effects of a function with the given labels."
  def labels(labels, id) do
    %{Effects.none() | labels: Map.new(labels, &{&1, [{@here, id}]})}
  end

  defp trusted(state, {_, name, _} = id, entry, args) do
    capabilities = Value.capabilities({:values, args})

    # Functions without effects can only return what they are given. Other functions could return
    # something that was stored or sent earlier.
    unknown =
      if entry.labels == [] and name != :binary_to_term,
        do: Value.opaque(capabilities),
        else: Value.opaque([:dynamic])

    value = Spec.result(state.beam, id, unknown)
    {effects, _, state} = runs(state, entry.runs, args)

    {reached, _, state} =
      if entry.calls_arguments != nil,
        do: reach_known(state, capabilities),
        else: nothing(state)

    reached = isolate(reached, entry.calls_arguments)
    effects = labels(entry.labels, id) |> Effects.join(effects) |> Effects.join(reached)
    {effects, value, state}
  end

  defp runs(state, nil, _args), do: nothing(state)

  defp runs(state, {where, what, position}, args) do
    {effects, value, state} =
      case {what, Enum.drop(args, position)} do
        {:fun, [fun | _]} ->
          run(state, :apply, [fun])

        {:mfa, [module, name, args | _]} ->
          run(state, :apply_mfa, [module, name, args])

        {:mfa_tuple, [mfa | _]} ->
          run(state, :apply_mfa, for(i <- 0..2, do: Value.project(mfa, {:elem, i})))

        # The function gets an additional first argument, such as an element of an enumerable.
        {:prefixed_mfa_tuple, [mfa | _]} ->
          [module, name, rest] = for i <- 0..2, do: Value.project(mfa, {:elem, i})
          run(state, :apply_mfa, [module, name, Value.cons(Value.widen({:values, args}), rest)])

        {:prefixed_mfa, [module, name, rest | _]} ->
          run(state, :apply_mfa, [module, name, Value.cons(Value.opaque([:dynamic]), rest)])

        {{:callbacks, _} = op, [module | _]} ->
          run(state, op, [module])

        {:supervisor, [module, arg | _]} ->
          {effects, result, state} = run(state, {:remote, :init}, [module, arg])
          {more_effects, value, state} = run(state, :start_children, [result])
          {Effects.join(effects, more_effects), value, state}

        {:child, [spec | _]} ->
          run(state, :start_child, [spec])

        # Also accepts a module, alone or with an argument, which has a function for this.
        {:any_child, [spec | _]} ->
          supervisor = Value.atom(Supervisor)
          args = [supervisor, spec, Value.from_term([])]
          {effects, child, state} = run(state, {:remote, :child_spec}, args)

          {more_effects, value, state} =
            run(state, :start_child, [Value.join(spec, child)])

          {Effects.join(effects, more_effects), value, state}
      end

    {isolate(effects, where), value, state}
  end

  # Exceptions do not leave the process they are raised in.
  defp isolate(effects, :spawn), do: Effects.handle(effects, Effects.exceptions())
  defp isolate(effects, _), do: effects

  defp summary(state, key) do
    state = update_in(state.depends, &MapSet.put(&1, key))
    {Map.get(state.summaries, key, %{effects: Effects.none(), value: Value.none()}), state}
  end

  @doc """
  Bounds the number of latent effects.

  Functions walking recursive data may depend on many parts of it, which are merged. Those
  depending on many different results are treated as if nothing was known about these.
  """
  def limit_latent(state, effects) do
    counts = Enum.frequencies_by(effects.latent, fn {{op, _, handled}, _} -> {op, handled} end)
    many? = too_many_latent?(effects)

    {crowded, rest} =
      Map.split_with(effects.latent, fn {{op, _, handled}, _} ->
        many? or counts[{op, handled}] > @max_latent
      end)

    merged = Effects.merge_latent(%{Effects.none() | latent: crowded})

    {on_results, on_parameters} =
      Map.split_with(merged.latent, fn {{_, head, _}, _} ->
        match?([{:sym, {:result, _, _}, _}], Map.keys(head))
      end)

    effects = Effects.join(%{effects | latent: rest}, %{merged | latent: on_parameters})

    Enum.reduce(on_results, {effects, state}, fn
      {{op, head, handled}, {args, origin}}, {effects, state} ->
        {more, _value, state} = run(state, op, [Value.widen(head) | args])
        {Effects.join(effects, trace(more, origin, handled)), state}
    end)
  end

  @doc "Whether there are more latent effects than one function may have."
  def too_many_latent?(effects), do: map_size(effects.latent) > @max_latent_total

  # The effects of a formerly latent call, which was found at the end of `origin`.
  defp trace(effects, origin, handled) do
    {path, [{site, _}]} = Enum.split(origin, -1)
    effects |> Effects.handle(handled) |> locate(site) |> Effects.map_origins(&(path ++ &1))
  end

  # Replaces the parameters in a summary by the arguments, and runs what was latent.
  defp instantiate(state, id, summary, args) do
    args = Enum.map(args, &Value.normalize/1)
    labels = %{summary.effects | latent: %{}}

    if state.depth >= @max_depth and summary.effects.latent != %{} do
      {effects, value, state} = unknown(state, :depth)
      {Effects.join(called(labels, id), effects), value, state}
    else
      state = %{state | depth: state.depth + 1}

      {effects, state} =
        Enum.reduce(summary.effects.latent, {labels, state}, fn latent, {effects, state} ->
          {more, _value, state} = instantiate_latent(state, latent, args)
          {Effects.join(effects, more), state}
        end)

      {effects, state} = limit_latent(state, effects)

      {value, state} = substitute(summary.value, args, %{}, state)
      {called(effects, id), value, %{state | depth: state.depth - 1}}
    end
  end

  defp called(effects, id), do: Effects.map_origins(effects, &[{@here, id} | &1])

  defp instantiate_latent(state, {{op, head, handled}, {op_args, origin}}, args) do
    {[head | op_args], state} =
      Enum.map_reduce([head | op_args], state, &substitute(&1, args, %{}, &2))

    head = if op in [:reach, :reach_known], do: Value.widen(head), else: head
    {effects, value, state} = run(state, op, [head | op_args])
    {trace(effects, origin, handled), value, state}
  end

  ## Substitution

  @doc """
  Replaces parameters by arguments, and references to recursive values by the values given in
  `recursive`. Symbolic results are computed if they do not depend on a parameter anymore.
  """
  def substitute({:values, values}, args, recursive, state) do
    {values, state} = Enum.map_reduce(values, state, &substitute(&1, args, recursive, &2))
    {{:values, values}, state}
  end

  def substitute(value, args, recursive, state) do
    Enum.reduce(value, {Value.none(), state}, fn {key, payload}, {result, state} ->
      {value, state} = substitute_alternative(key, payload, args, recursive, state)
      {Value.join(result, value), state}
    end)
  end

  defp substitute_alternative(
         {:sym, {:param, index}, path} = key,
         payload,
         args,
         _recursive,
         state
       ) do
    # Without arguments, only recursive values are replaced.
    if args == [],
      do: {%{key => payload}, state},
      else: {args |> Enum.at(index) |> Value.follow(path), state}
  end

  defp substitute_alternative({:sym, {:result, op, head}, path}, payload, args, recursive, state) do
    {new_head, state} = substitute(head, args, recursive, state)
    key = {:sym, {:result, op, head}, []}

    call = fn result, state ->
      recursive = Map.put(recursive, key, result)
      {payload, state} = Enum.map_reduce(payload, state, &substitute(&1, args, recursive, &2))
      # The effects of this call are among the latent ones of the function.
      {_effects, value, state} = run(state, op, [new_head | payload])
      {value, state}
    end

    {value, state} = fixpoint(call, Value.none(), @max_unfold, state)
    {Value.follow(value, path), state}
  end

  defp substitute_alternative({:rec, key, path} = alternative, [], _args, recursive, state) do
    case recursive do
      %{^key => value} -> {Value.follow(value, path), state}
      %{} -> {%{alternative => []}, state}
    end
  end

  defp substitute_alternative(:opaque, capabilities, args, _recursive, state) when args != [] do
    capabilities =
      Enum.reduce(capabilities, MapSet.new(), fn
        {:param, index}, acc ->
          args |> Enum.at(index) |> Value.capabilities() |> MapSet.union(acc)

        capability, acc ->
          MapSet.put(acc, capability)
      end)

    {Value.opaque(capabilities), state}
  end

  defp substitute_alternative({:fun, id} = key, captured, args, recursive, state) do
    {captured, state} =
      Enum.map_reduce(captured, state, &substitute(&1, args, Map.delete(recursive, key), &2))

    {Value.fun(id, captured), state}
  end

  defp substitute_alternative(key, payload, args, recursive, state) do
    {payload, state} =
      Value.map_payload(key, payload, state, &substitute(&1, args, recursive, &2))

    {%{key => payload}, state}
  end

  @doc "Passes a value to `call`, and then its result, any number of times."
  @spec fold(t, Value.t(), (Value.t(), t -> outcome)) :: outcome
  def fold(state, value, call) do
    next = fn value, state ->
      {_effects, value, state} = call.(value, state)
      {value, state}
    end

    {value, state} = fixpoint(next, value, @max_unfold, state)
    {effects, _value, state} = call.(value, state)
    {effects, value, state}
  end

  defp fixpoint(call, previous, steps, state) do
    {value, state} = call.(previous, state)
    value = previous |> Value.join(value) |> Value.normalize()
    value = if steps > 0, do: value, else: Value.flatten(value)

    if value == previous, do: {value, state}, else: fixpoint(call, value, steps - 1, state)
  end
end
