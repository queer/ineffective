defmodule Ineffective.Effects do
  @moduledoc """
  Sets of effects, together with where each effect comes from.

  There are two kinds, and what belongs to some of them:

    * *labels* such as `:io`, which name an effect. See `Ineffective.Native` for a list.
    * *latent* effects: the effects of a call that depends on a parameter. They make signatures
      polymorphic. `Enum.map/2` has the latent effect of calling its second argument.
    * what is *raised*: for each kind of exception, what can be reached through the reasons. Whoever
      catches one may call it. Reasons with nothing to call are left out.

  A latent effect has the key `{op, head, handled}`, where `op` is a kind of call (see
  `Ineffective.Call`), `head` is the symbolic value it depends on and `handled` are the effects
  handled around it, mostly exceptions which are caught. Its payload are the remaining arguments.

  ## Handled effects

  What is handled around a call is a list of

      :label                  this effect, wherever it happens
      {:raise, module}        exceptions of this type
      {:in_process, label}    this effect, unless it happens in another process
      {:elsewhere, :all}      nothing, but the call is made in another process, or may be
      {:during, rule}         nothing, but the call is made while a function with this rule runs

  The last two are marks. They turn labels into those of the next section, see `mark/2`.

  ## Origins

  The origin of an effect is the chain of calls leading to it, as a list of `{site, callee}`. The
  first one found is kept. Origins only explain effects, they never influence inference.

  ## Types of exceptions

  An exception of known type has the label `{:raise, module}` during inference, so that `rescue` can
  select it. `:raise` stands for all others.

  ## Where effects happen

  An effect of a project's own which happens in another process has the label `{:elsewhere, label}`,
  as a handler may only apply to its own process. Effects of callbacks given to a function with a
  rule for these also have the label `{:during, rule, label}`. This one is not passed on to callers.

  `forget_details/1` replaces all of these by simple labels.
  """

  alias Ineffective.{Native, Value}

  @type label :: atom
  @type mark :: {:elsewhere, :all} | {:during, rule :: String.t()}
  @type handled :: label | {:raise, module} | {:in_process, label} | mark
  @type op :: atom | tuple
  @type key :: {op, head :: Value.t(), [handled]}
  @type origin :: [{Ineffective.Core.site(), callee :: term}]
  @type t :: %{
          labels: %{(label | tuple) => origin},
          latent: %{key => {[Value.t()], origin}},
          raised: %{label => Value.t()}
        }

  @exceptions [:raise, :throw, :exit]
  @elsewhere {:elsewhere, :all}

  @none %{labels: %{}, latent: %{}, raised: %{}}

  def none, do: @none

  @doc "The labels of effects that unwind the stack."
  def exceptions, do: @exceptions

  def label(label, origin), do: %{@none | labels: %{label => origin}}

  def latent(op, head, args, origin),
    do: %{@none | latent: %{{op, head, []} => {args, origin}}}

  @doc "The reason of exceptions, which have labels of their own."
  def raised(labels, reason), do: %{@none | raised: Map.new(labels, &{&1, reason})}

  @doc "Joins two sets. Of two origins the shorter one is kept, or else the one with the first site."
  def join(left, right) do
    %{
      labels: merge(left.labels, right.labels, fn _label, a, b -> shorter(a, b) end),
      latent:
        merge(left.latent, right.latent, fn _key, {args1, a}, {args2, b} ->
          {Enum.zip_with(args1, args2, &Value.join/2), shorter(a, b)}
        end),
      raised: merge(left.raised, right.raised, fn _label, a, b -> Value.join(a, b) end)
    }
  end

  # Most sets lack some of these.
  defp merge(left, right, _fun) when map_size(right) == 0, do: left
  defp merge(left, right, _fun) when map_size(left) == 0, do: right
  defp merge(left, right, fun), do: Map.merge(left, right, fun)

  defp shorter(same, same), do: same

  defp shorter(a, b) do
    case compare_lengths(a, b) do
      :lt -> a
      :gt -> b
      :eq -> min(a, b)
    end
  end

  defp compare_lengths([_ | a], [_ | b]), do: compare_lengths(a, b)
  defp compare_lengths([], []), do: :eq
  defp compare_lengths([], _), do: :lt
  defp compare_lengths(_, []), do: :gt

  @doc "Whether two sets have the same effects, no matter where these come from."
  def equal?(left, right) do
    Map.keys(left.labels) == Map.keys(right.labels) and left.raised == right.raised and
      map_size(left.latent) == map_size(right.latent) and
      Enum.all?(left.latent, fn {key, {args, _}} ->
        match?(%{^key => {^args, _}}, right.latent)
      end)
  end

  @doc "Removes effects which are handled, such as exceptions which are caught."
  def handle(effects, []), do: effects

  def handle(effects, handled) do
    # Which types a function raises that is not known yet cannot be told apart.
    outer = Enum.reject(handled, &match?({:raise, _}, &1))

    latent = handle_latent(effects, &around(&1, outer))

    %{
      latent
      | labels: handle_labels(effects.labels, handled),
        raised: Map.drop(effects.raised, handled)
    }
  end

  # Calls which only differed in what is handled become the same.
  defp handle_latent(effects, fun) do
    for {{op, head, handled}, payload} <- effects.latent, reduce: none() do
      acc -> join(acc, %{@none | latent: %{{op, head, fun.(handled)} => payload}})
    end
  end

  @doc """
  Marks everything as happening in another process, or while a function with a rule for callbacks
  runs. Marks are among the handled effects of a latent one.
  """
  @spec mark(t, [mark]) :: t
  def mark(effects, marks), do: handle(effects, marks)

  @doc """
  Applies the declaration of a function to its effects.

  Marks, and what is handled in the same process, are about functions given as arguments. A
  declaration vouches for the process in which these are called, but not for what they do.
  """
  @spec declare(t, [handled]) :: t
  def declare(effects, handled) do
    {of_arguments, everywhere} = Enum.split_with(handled, &is_tuple/1)
    effects = handle(effects, everywhere)

    latent = handle_latent(effects, &Enum.sort(Enum.uniq(of_arguments ++ &1)))
    %{effects | labels: handle_labels(effects.labels, in_process(handled)), latent: latent.latent}
  end

  defp in_process(handled), do: Enum.filter(handled, &match?({:in_process, _}, &1))

  @doc "Marks everything as happening in another process, or maybe doing so."
  def elsewhere(effects), do: mark(effects, [@elsewhere])

  @doc """
  The marks of any latent effect.

  They have to be kept for all effects if it is forgotten which ones they are for.
  """
  @spec marks(t) :: [mark]
  def marks(effects) do
    effects.latent
    |> Enum.flat_map(fn {{_, _, handled}, _} -> only_marks(handled) end)
    |> Enum.uniq()
  end

  @doc """
  What is handled if it is forgotten which latent effect is which: only what all of them have in
  common, but the marks of any.
  """
  @spec common_handled(Enumerable.t({key, term})) :: [handled]
  def common_handled(latent) do
    all = for {{_, _, handled}, _} <- latent, do: handled
    common = Enum.reduce(all, fn left, right -> Enum.filter(left, &(&1 in right)) end)
    Enum.sort(Enum.uniq(common ++ marks(%{latent: latent})))
  end

  @doc "Leaves out what is handled."
  @spec only_marks([handled]) :: [mark]
  def only_marks(handled), do: Enum.filter(handled, &mark?/1)

  defp mark?({kind, _}), do: kind in [:elsewhere, :during]
  defp mark?(_label), do: false

  # A handler for its own process does not apply to a call which is made in another one.
  defp around(inner, outer) do
    outer =
      if @elsewhere in inner, do: Enum.reject(outer, &match?({:in_process, _}, &1)), else: outer

    Enum.sort(Enum.uniq(outer ++ inner))
  end

  # The order matters. Marks for another process are set by the innermost handler, see `around/2`.
  defp handle_labels(labels, handled) do
    during =
      for {:during, rule} <- handled,
          {label, origin} <- labels,
          simple = simple(label),
          into: %{},
          do: {{:during, rule, simple}, origin}

    labels = Map.drop(labels, for({:in_process, label} <- handled, do: label))

    labels =
      if @elsewhere in handled,
        do: Map.new(labels, fn {label, origin} -> {elsewhere_label(label), origin} end),
        else: labels

    labels
    |> Map.drop(handled ++ for(label <- handled, is_atom(label), do: {:elsewhere, label}))
    |> Map.reject(fn {label, _} -> :raise in handled and match?({:raise, _}, label) end)
    |> Map.merge(during)
  end

  # Where other effects happen makes no difference.
  defp elsewhere_label(label),
    do: if(is_atom(label) and label not in Native.labels(), do: {:elsewhere, label}, else: label)

  defp simple(label) when is_atom(label), do: label
  defp simple({:raise, _type}), do: :raise
  defp simple({:elsewhere, label}), do: label
  defp simple(_label), do: nil

  @doc "The effects a function has for its callers, who are not checked for its use of callbacks."
  def for_callers(effects) do
    %{effects | labels: Map.reject(effects.labels, &match?({{:during, _, _}, _}, &1))}
  end

  @doc "The effects of callbacks which are given to functions with a rule for them."
  @spec during(t) :: [{rule :: String.t(), label, origin}]
  def during(effects),
    do: for({{:during, rule, label}, origin} <- effects.labels, do: {rule, label, origin})

  @doc "The labels of raised exceptions with a known type."
  def raised_types(effects), do: for({{:raise, _} = type, _} <- effects.labels, do: type)

  @doc "Leaves only simple labels, with the shortest origin."
  def forget_details(effects) do
    %{labels: labels} = for_callers(effects)
    {simple, detailed} = Map.split_with(labels, fn {label, _} -> is_atom(label) end)

    labels =
      detailed
      |> Enum.sort_by(fn {label, origin} -> {length(origin), label} end)
      |> Enum.reduce(simple, fn {label, origin}, labels ->
        Map.put_new(labels, simple(label), origin)
      end)

    %{effects | labels: labels}
  end

  @doc """
  Merges latent effects of the same kind that depend on the same parameter, or on what is returned
  by any of them.

  This forgets on which part of the parameter they depend, and what is handled around only some
  of them.
  """
  def merge_latent(effects) do
    {on_parameters, latent} =
      Map.split_with(effects.latent, fn {{_, head, _}, _} ->
        case Map.keys(head) do
          [{:sym, root, _}] -> elem(root, 0) in [:param, :returned]
          keys -> keys == [:opaque]
        end
      end)

    merged =
      on_parameters
      |> Enum.group_by(fn {{op, head, _}, _} -> {op, Value.merge_roots(head)} end)
      |> Enum.map(fn
        {_, [{key, payload}]} -> %{@none | latent: %{key => payload}}
        {{op, head}, group} -> merge_group(op, head, group)
      end)

    Enum.reduce(merged, %{effects | latent: latent}, &join(&2, &1))
  end

  defp merge_group(op, head, group) do
    key = {op, head, common_handled(group)}

    group
    |> Enum.map(fn {_, payload} -> %{@none | latent: %{key => payload}} end)
    |> Enum.reduce(&join(&2, &1))
  end

  def pop_label(effects, label) do
    {origin, labels} = Map.pop(effects.labels, label)
    {origin != nil, %{effects | labels: labels}}
  end

  @doc """
  Replaces rethrown exceptions by all exceptions.

  This is needed if an exception is raised again after the handler that caught it has returned.
  """
  def release_rethrown(effects) do
    {rethrown, labels} = Map.split_with(effects.labels, &match?({{:rethrow, _}, _}, &1))

    Enum.reduce(rethrown, %{effects | labels: labels}, fn {_, origin}, effects ->
      join(effects, %{@none | labels: Map.new(@exceptions, &{&1, origin})})
    end)
  end

  @doc "Whether an exception could be among the effects."
  def may_raise?(effects, exception) do
    Enum.any?([exception, :hook, :dynamic, :unavailable], &is_map_key(effects.labels, &1)) or
      Enum.any?(effects.latent, fn {{_, _, handled}, _} -> exception not in handled end)
  end

  @doc "Updates the origins of all effects."
  def map_origins(effects, fun) do
    %{
      effects
      | labels: Map.new(effects.labels, fn {label, origin} -> {label, fun.(origin)} end),
        latent:
          Map.new(effects.latent, fn {key, {args, origin}} -> {key, {args, fun.(origin)}} end)
    }
  end
end
