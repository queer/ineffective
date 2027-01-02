defmodule Ineffective.Solver do
  @moduledoc """
  Computes the summaries of functions and of everything they call.

  Summaries of recursive functions depend on themselves, so they are computed as the least
  fixpoint: every summary starts out empty, and a function is evaluated again whenever the summary
  of something it uses has grown. This ends as summaries only grow and the domain is finite.

  Summaries which grow too often lose details, so in large groups of recursive functions, the result
  depends on the order of evaluation. Functions are followed in the order of their names, as that of
  a set differs between runs of the VM.
  """

  alias Ineffective.{Beam, Call, Declaration, Effects, Eval, Memo, Value}

  # Summaries growing this many times lose their structure to speed up convergence.
  @max_updates 3

  # What is left may still go back and forth between different forms, such as when a tuple is merged
  # into an opaque value and appears again. Only few summaries grow this many times otherwise, and
  # they then lose everything but their capabilities.
  @max_widened 32

  # With more incomplete summaries than this, all of them proceed evenly, see `next/2`.
  @max_eager 300

  # Besides functions, there are summaries for a function called with certain arguments, for one that
  # is called with nothing known about its arguments, for a function of any module or struct, and for
  # any function of a module.
  @type key ::
          Ineffective.Core.id()
          | {:variant, Ineffective.Core.id(), Call.selection()}
          | {:reach, key}
          | {:any_module | :any_struct, atom, arity}
          | {:any_function, module, arity | :any}
  @type summaries :: %{key => Call.summary()}

  # `dependents` tells which summaries use a given one. Of those known before, this is only needed
  # if they may get outdated, see `Ineffective.Cache`.
  @type known :: %{
          :summaries => summaries,
          :dependents => %{key => MapSet.t(key)},
          optional(atom) => term
        }
  @type result :: %{
          :summaries => summaries,
          :dependents => %{key => MapSet.t(key)},
          optional(atom) => term
        }

  @doc """
  Computes summaries for all `roots` and their dependencies.

  `assumed` maps functions or modules to labels which are used instead of inferring them, and
  whether they are leaves, see `Ineffective.Assumptions`.
  `declared` maps functions to effects they have or handle in addition to that.
  `known` are summaries which were computed before, including everything they depend on.
  """
  @spec run(Beam.t(), [Ineffective.Core.id()], map, Declaration.t(), known) :: result
  def run(
        beam,
        roots,
        assumed \\ %{},
        declared \\ %{},
        known \\ %{summaries: %{}, dependents: %{}}
      ) do
    solver = %{
      beam: beam,
      assumed: assumed,
      declared: declared,
      summaries: known.summaries,
      lasting: %Memo{},
      updates: %{},
      # Which summaries use a given one.
      dependents: known.dependents,
      # Summaries to compute again.
      outdated: MapSet.new(),
      # Which latent effects of a summary are merged as there are too many, see `Call.crowded/2`.
      crowded: %{},
      # Summaries that may still change, in the order of their discovery, most recent first.
      open: [],
      positions: %{},
      next_position: 0
    }

    roots
    |> Enum.sort()
    |> Enum.reduce(solver, fn root, solver ->
      {solver, _} = follow(solver, root)
      solver
    end)
  end

  # Mutually recursive functions form a group, which is completed before anything that uses it.
  # Groups are found with Tarjan's algorithm for strongly connected components. The difference is
  # that calls are only discovered by evaluating functions, so groups may still grow later.
  #
  # Returns the lowest position of an open summary the given one depends on, or `:none`, which is
  # greater than any number.
  defp follow(solver, key) do
    cond do
      is_map_key(solver.positions, key) ->
        {solver, solver.positions[key]}

      is_map_key(solver.summaries, key) ->
        {solver, :none}

      true ->
        position = solver.next_position

        solver = %{
          solver
          | open: [key | solver.open],
            positions: Map.put(solver.positions, key, position),
            next_position: position + 1
        }

        {solver, lowest} = evaluate(solver, key)
        complete(solver, position, lowest)
    end
  end

  # Completes the group starting at a position, unless it is part of a larger one.
  defp complete(solver, position, lowest) when lowest < position, do: {solver, lowest}

  defp complete(solver, position, _lowest) do
    case next(solver, position) do
      nil ->
        {completed, open} = Enum.split_while(solver.open, &(solver.positions[&1] >= position))
        {%{solver | open: open, positions: Map.drop(solver.positions, completed)}, :none}

      key ->
        {solver, lowest} = evaluate(solver, key)
        complete(solver, position, lowest)
    end
  end

  # The outdated summary to compute next. The most recent ones are likely used by the others, so they
  # come first until they lose their structure, and many of them are complete by then. Of the others,
  # those updated least often come first. With many incomplete summaries this holds for all of them:
  # completing the most recent ones first hardly ends for groups of thousands of functions.
  defp next(solver, position) do
    eager = if map_size(solver.positions) > @max_eager, do: 0, else: @max_updates + 1

    solver.outdated
    |> Enum.filter(&(solver.positions[&1] >= position))
    |> Enum.min_by(&{max(solver.updates[&1], eager), -solver.positions[&1]}, fn -> nil end)
  end

  defp evaluate(solver, key) do
    state = struct!(Call, Map.take(solver, [:beam, :summaries, :assumed, :declared, :lasting]))
    {effects, value, state} = summarize(state, key)

    previous = Map.get(solver.summaries, key, %{effects: Effects.none(), value: Value.none()})
    effects = Effects.join(previous.effects, effects)
    crowded = Call.crowded(effects, Map.get(solver.crowded, key, MapSet.new()))
    {effects, %{depends: depends, lasting: lasting}} = Call.limit_latent(state, effects, crowded)
    # Limiting forgets details, but not what is declared.
    effects = declare(state, key, effects)

    solver =
      %{solver | lasting: lasting, crowded: Map.put(solver.crowded, key, crowded)}
      |> Map.update!(:outdated, &MapSet.delete(&1, key))
      |> add_dependencies(key, depends)
      |> update(key, previous, %{effects: effects, value: Value.join(previous.value, value)})

    depends
    |> Enum.sort()
    |> Enum.reduce({solver, :none}, fn dependency, {solver, lowest} ->
      {solver, position} = follow(solver, dependency)
      {solver, min(lowest, position)}
    end)
  end

  defp update(solver, key, previous, joined) do
    updates = Map.get(solver.updates, key, 0)
    solver = put_in(solver.updates[key], updates + 1)
    settled = bound(joined, &Value.normalize/1)
    # A summary which does not grow anymore keeps its structure, however long that took.
    summary =
      cond do
        updates <= @max_updates or same?(settled, previous) -> settled
        updates <= @max_widened -> bound(joined, &Value.flatten/1)
        true -> forget(joined, previous)
      end

    if is_map_key(solver.summaries, key) and same?(summary, previous) do
      # There may still be shorter origins.
      put_in(solver.summaries[key].effects, summary.effects)
    else
      outdated = Map.get(solver.dependents, key, MapSet.new())

      %{
        solver
        | summaries: Map.put(solver.summaries, key, summary),
          lasting: Memo.changed(solver.lasting, key),
          outdated: MapSet.union(solver.outdated, outdated)
      }
    end
  end

  defp same?(summary, previous),
    do: summary.value == previous.value and Effects.equal?(summary.effects, previous.effects)

  defp add_dependencies(solver, key, depends) do
    dependents =
      for dependency <- MapSet.to_list(depends), reduce: solver.dependents do
        dependents ->
          Map.update(dependents, dependency, MapSet.new([key]), &MapSet.put(&1, key))
      end

    %{solver | dependents: dependents}
  end

  # Leaves only capabilities, and adds them to the previous ones. There is a limited number of them.
  defp forget(%{effects: effects, value: value}, previous) do
    latent =
      Map.new(effects.latent, fn {key, {args, origin}} ->
        args =
          case previous.effects.latent do
            %{^key => {before, _}} -> Enum.zip_with(args, before, &forget_structure/2)
            %{} -> Enum.map(args, &forget_structure(&1, Value.none()))
          end

        {key, {args, origin}}
      end)

    %{
      effects: %{effects | latent: latent},
      value: forget_structure(value, previous.value)
    }
  end

  defp forget_structure(value, previous) do
    if value == Value.none(), do: value, else: Value.widen({:values, [value, previous]})
  end

  defp bound(%{effects: effects, value: value}, fun) do
    latent =
      Map.new(effects.latent, fn {key, {args, origin}} ->
        {key, {Enum.map(args, fun), origin}}
      end)

    %{effects: %{effects | latent: latent}, value: fun.(value)}
  end

  defp summarize(state, {:reach, id}), do: Call.reach_summary(state, id)

  defp summarize(state, {kind, _name, _arity} = key) when kind in [:any_module, :any_struct],
    do: Call.any_module_summary(state, key)

  defp summarize(state, {:any_function, module, arity}),
    do: Call.any_function_summary(state, module, arity)

  defp summarize(state, {:variant, id, selection}), do: summarize(state, id, selection)
  defp summarize(state, id), do: summarize(state, id, %{})

  defp summarize(state, {_, _, arity} = id, selection) do
    function = Beam.function(state.beam, id)

    # Only a function to analyse is native, as others are called without a summary.
    if Beam.native?(state.beam, id) do
      args = for index <- 0..(arity - 1)//1, do: Value.param(index)
      {effects, value, state} = Call.invoke(state, id, args)
      {Call.locate(effects, function.site), value, state}
    else
      Eval.summary(state, function, selection)
    end
  end

  defp declare(state, {:variant, id, _selection}, effects), do: declare(state, id, effects)

  defp declare(_state, {kind, _, _}, effects)
       when kind in [:any_module, :any_struct, :any_function],
       do: effects

  defp declare(state, {_, _, _} = id, effects) do
    %{site: site} = Beam.function(state.beam, id)
    declaration = Declaration.get(state.declared, state.beam, id)
    Declaration.apply_to(effects, declaration, [{site, :declared}])
  end

  defp declare(_state, {:reach, _key}, effects), do: effects
end
