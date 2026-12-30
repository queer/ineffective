defmodule Ineffective.Solver do
  @moduledoc """
  Computes the summaries of functions and of everything they call.

  Summaries of recursive functions depend on themselves, so they are computed as the least
  fixpoint: every summary starts out empty, and a function is evaluated again whenever the summary
  of something it uses has grown. This ends as summaries only grow and the domain is finite.
  """

  alias Ineffective.{Beam, Call, Effects, Eval, Spec, Trusted, Value}

  # Summaries growing this many times lose their structure to speed up convergence.
  @max_updates 8

  @type key :: Ineffective.Core.id() | {:reach, Ineffective.Core.id()}

  @doc """
  Returns summaries for all `roots` and their dependencies.

  `assumed` maps functions or modules to labels which are used instead of inferring them.
  """
  @spec run(Beam.t(), [Ineffective.Core.id()], map) :: %{key => Call.summary()}
  def run(beam, roots, assumed \\ %{}) do
    solver = %{
      beam: beam,
      assumed: assumed,
      summaries: %{},
      updates: %{},
      # Those that once had too many latent effects. They stay merged, so that summaries only grow.
      crowded: MapSet.new(),
      # Which summaries use a given one.
      dependents: %{},
      # Summaries to compute, as `{updates, -position, key}`. A callee gets a higher position than the
      # caller that discovers it. Evaluating the highest one first approximates a bottom-up order.
      # Those updated least often are preferred, so that recursive functions proceed evenly.
      queue: :gb_sets.new(),
      positions: %{},
      next_position: 1
    }

    solver =
      Enum.reduce(roots, solver, fn root, solver -> solver |> discover(root) |> iterate() end)

    solver.summaries
  end

  # Something that was discovered before, but not evaluated yet, moves to the front.
  defp discover(solver, key) when is_map_key(solver.summaries, key), do: solver

  defp discover(solver, key) do
    queue = :gb_sets.del_element(queued(solver, key), solver.queue)
    positions = Map.put(solver.positions, key, solver.next_position)

    enqueue(
      %{solver | queue: queue, positions: positions, next_position: solver.next_position + 1},
      key
    )
  end

  defp enqueue(solver, key),
    do: %{solver | queue: :gb_sets.add_element(queued(solver, key), solver.queue)}

  defp queued(solver, key),
    do: {Map.get(solver.updates, key, 0), -Map.get(solver.positions, key, 0), key}

  defp iterate(solver) do
    if :gb_sets.is_empty(solver.queue) do
      solver
    else
      {{_, _, key}, queue} = :gb_sets.take_smallest(solver.queue)
      evaluate(%{solver | queue: queue}, key)
    end
  end

  defp evaluate(solver, key) do
    state = %Call{beam: solver.beam, summaries: solver.summaries, assumed: solver.assumed}
    {effects, value, %{depends: depends}} = summarize(state, key)

    previous = Map.get(solver.summaries, key, %{effects: Effects.none(), value: Value.none()})
    updates = Map.get(solver.updates, key, 0)
    bound = if updates > @max_updates, do: &Value.widen/1, else: &Value.normalize/1
    joined = Effects.join(previous.effects, effects)
    crowded? = key in solver.crowded or Call.too_many_latent?(joined)
    joined = if crowded?, do: Effects.merge_latent(joined), else: joined

    summary = %{
      effects: bound_latent(joined, bound),
      value: bound.(Value.join(previous.value, value))
    }

    changed? =
      not is_map_key(solver.summaries, key) or summary.value != previous.value or
        not Effects.equal?(summary.effects, previous.effects)

    solver
    |> then(&if(changed?, do: put_in(&1.summaries[key], summary), else: &1))
    |> put_in([:updates, key], updates + 1)
    |> then(
      &if(crowded?, do: update_in(&1.crowded, fn set -> MapSet.put(set, key) end), else: &1)
    )
    |> add_dependencies(key, depends)
    |> then(&if(changed?, do: outdate_dependents(&1, key), else: &1))
    |> iterate()
  end

  defp bound_latent(effects, bound) do
    latent =
      Map.new(effects.latent, fn {key, {args, origin}} ->
        {key, {Enum.map(args, bound), origin}}
      end)

    %{effects | latent: latent}
  end

  defp summarize(state, {:reach, id}), do: Call.reach_summary(state, id)

  defp summarize(state, {module, _, _} = id) do
    {effects, value, state} =
      Eval.summary(%{state | module: module}, Beam.function(state.beam, id))

    {effects, state} = Call.limit_latent(state, effects)
    effects = %{effects | labels: observable(state.beam, id, effects.labels)}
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
    labels = Map.drop(labels, Trusted.encapsulated(module, name))

    cond do
      not Beam.standard?(beam, module) ->
        labels

      bang?(name) ->
        Map.put_new(labels, :raise, [{Beam.function(beam, id).site, {:erlang, :error, 1}}])

      true ->
        Map.delete(labels, :raise)
    end
  end

  defp bang?(name) when is_atom(name), do: name |> Atom.to_string() |> String.ends_with?("!")
  defp bang?({:fn, _, _, _}), do: false

  defp add_dependencies(solver, key, depends) do
    Enum.reduce(depends, solver, fn dependency, solver ->
      dependents = Map.get(solver.dependents, dependency, MapSet.new())

      put_in(solver.dependents[dependency], MapSet.put(dependents, key))
      |> discover(dependency)
    end)
  end

  defp outdate_dependents(solver, key),
    do: solver.dependents |> Map.get(key, []) |> Enum.reduce(solver, &enqueue(&2, &1))
end
