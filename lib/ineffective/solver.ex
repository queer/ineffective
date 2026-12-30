defmodule Ineffective.Solver do
  @moduledoc """
  Computes the summaries of functions and of everything they call.

  Summaries of recursive functions depend on themselves, so they are computed as the least
  fixpoint: every summary starts out empty, and a function is evaluated again whenever the summary
  of something it uses has grown. This ends as summaries only grow and the domain is finite.
  """

  alias Ineffective.{Beam, Call, Declaration, Effects, Eval, Spec, Trusted, Value}

  # Summaries growing this many times lose their structure to speed up convergence.
  @max_updates 4

  @type key :: Ineffective.Core.id() | {:reach, Ineffective.Core.id()}
  @type summaries :: %{key => Call.summary()}

  # `dependents` tells which summaries use a given one.
  @type result :: %{
          :summaries => summaries,
          :dependents => %{key => MapSet.t(key)},
          optional(atom) => term
        }

  @doc """
  Computes summaries for all `roots` and their dependencies.

  `assumed` maps functions or modules to labels which are used instead of inferring them.
  `declared` maps functions to effects they have or handle in addition to that.
  `known` are summaries which were computed before, including everything they depend on.
  """
  @spec run(Beam.t(), [Ineffective.Core.id()], map, Declaration.t(), summaries) :: result
  def run(beam, roots, assumed \\ %{}, declared \\ %{}, known \\ %{}) do
    solver = %{
      beam: beam,
      assumed: assumed,
      declared: declared,
      summaries: known,
      updates: %{},
      # Which summaries use a given one.
      dependents: %{},
      # Summaries to compute again.
      outdated: MapSet.new(),
      # Those that once had too many latent effects. They stay merged, so that summaries only grow.
      crowded: MapSet.new(),
      # Summaries that may still change, in the order of their discovery, most recent first.
      open: [],
      positions: %{},
      next_position: 0
    }

    Enum.reduce(roots, solver, fn root, solver ->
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
    solver.outdated
    |> Enum.filter(&(solver.positions[&1] >= position))
    # The most recent ones are likely used by the others. Those updated least often come first, so
    # that all members of a group proceed evenly.
    |> Enum.min_by(&{solver.updates[&1], -solver.positions[&1]}, fn -> nil end)
    |> case do
      nil ->
        {completed, open} = Enum.split_while(solver.open, &(solver.positions[&1] >= position))
        {%{solver | open: open, positions: Map.drop(solver.positions, completed)}, :none}

      key ->
        {solver, lowest} = evaluate(solver, key)
        complete(solver, position, lowest)
    end
  end

  defp evaluate(solver, key) do
    state = struct!(Call, Map.take(solver, [:beam, :summaries, :assumed, :declared]))
    {effects, value, %{depends: depends}} = summarize(state, key)

    solver =
      solver
      |> Map.update!(:outdated, &MapSet.delete(&1, key))
      |> add_dependencies(key, depends)
      |> update(key, effects, value)

    Enum.reduce(depends, {solver, :none}, fn dependency, {solver, lowest} ->
      {solver, position} = follow(solver, dependency)
      {solver, min(lowest, position)}
    end)
  end

  defp update(solver, key, effects, value) do
    previous = Map.get(solver.summaries, key, %{effects: Effects.none(), value: Value.none()})
    updates = Map.get(solver.updates, key, 0)

    joined = Effects.join(previous.effects, effects)
    crowded? = key in solver.crowded or Call.too_many_latent?(joined)
    joined = if crowded?, do: Effects.merge_latent(joined), else: joined
    crowded = if crowded?, do: MapSet.put(solver.crowded, key), else: solver.crowded
    solver = %{solver | updates: Map.put(solver.updates, key, updates + 1), crowded: crowded}

    joined = %{effects: joined, value: Value.join(previous.value, value)}
    settled = bound(joined, &Value.normalize/1)
    # A summary which does not grow anymore keeps its structure, however long that took.
    widen? = updates > @max_updates and not same?(settled, previous)
    summary = if widen?, do: bound(joined, &Value.flatten/1), else: settled

    if is_map_key(solver.summaries, key) and same?(summary, previous) do
      solver
    else
      outdated = Map.get(solver.dependents, key, MapSet.new())

      %{
        solver
        | summaries: Map.put(solver.summaries, key, summary),
          outdated: MapSet.union(solver.outdated, outdated)
      }
    end
  end

  defp same?(summary, previous),
    do: summary.value == previous.value and Effects.equal?(summary.effects, previous.effects)

  defp add_dependencies(solver, key, depends) do
    dependents =
      for dependency <- depends, reduce: solver.dependents do
        dependents ->
          Map.update(dependents, dependency, MapSet.new([key]), &MapSet.put(&1, key))
      end

    %{solver | dependents: dependents}
  end

  defp bound(%{effects: effects, value: value}, fun) do
    latent =
      Map.new(effects.latent, fn {key, {args, origin}} ->
        {key, {Enum.map(args, fun), origin}}
      end)

    %{effects: %{effects | latent: latent}, value: fun.(value)}
  end

  defp summarize(state, {:reach, id}), do: Call.reach_summary(state, id)

  defp summarize(state, {module, _, _} = id) do
    function = Beam.function(state.beam, id)
    {effects, value, state} = Eval.summary(%{state | module: module}, function)

    {effects, state} = Call.limit_latent(state, effects)
    effects = %{effects | labels: observable(state.beam, id, effects.labels)}
    declaration = Declaration.get(state.declared, state.beam, id)
    effects = Declaration.apply_to(effects, declaration, [{function.site, :declared}])
    {effects, refine(state.beam, id, value), state}
  end

  # Where inference lost track of a value, the typespec may still tell what it looks like.
  defp refine(beam, {module, name, _} = id, value) when is_atom(name) and value != %{} do
    if Beam.standard?(beam, module) do
      case Spec.primitive_result(beam, id) do
        {:ok, result} -> result
        :error -> refine_opaque(beam, id, value)
      end
    else
      value
    end
  end

  defp refine(_beam, _id, value), do: value

  defp refine_opaque(beam, id, %{opaque: capabilities} = value) do
    value
    |> Map.delete(:opaque)
    |> Value.join(Spec.result(beam, id, Value.opaque(capabilities)))
  end

  defp refine_opaque(_beam, _id, value), do: value

  defp observable(beam, {module, name, _} = id, labels) do
    labels = Effects.drop(labels, Trusted.encapsulated(module, name))

    cond do
      not Beam.standard?(beam, module) ->
        labels

      not bang?(name) ->
        Effects.drop(labels, [:raise])

      Enum.any?(Map.keys(labels), &(&1 == :raise or match?({:raise, _}, &1))) ->
        labels

      true ->
        Map.put(labels, :raise, [{Beam.function(beam, id).site, {:erlang, :error, 1}}])
    end
  end

  defp bang?(name) when is_atom(name), do: name |> Atom.to_string() |> String.ends_with?("!")
  defp bang?({:fn, _, _, _}), do: false
end
