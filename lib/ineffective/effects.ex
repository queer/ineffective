defmodule Ineffective.Effects do
  @moduledoc """
  Sets of effects, together with where each effect comes from.

  There are two kinds:

    * *labels* such as `:io`, which name an effect. See `Ineffective.Native` for a list.
    * *latent* effects: the effects of a call that depends on a parameter. They make signatures
      polymorphic. `Enum.map/2` has the latent effect of calling its second argument.

  A latent effect has the key `{op, head, handled}`, where `op` is a kind of call (see
  `Ineffective.Call`), `head` is the symbolic value it depends on and `handled` are the effects
  handled around it, mostly exceptions which are caught. Its payload are the remaining arguments.

  ## Origins

  The origin of an effect is the chain of calls leading to it, as a list of `{site, callee}`. The
  first one found is kept. Origins only explain effects, they never influence inference.

  ## Types of exceptions

  An exception of known type has the label `{:raise, module}` during inference, so that `rescue` can
  select it. `:raise` stands for all others. See `forget_types/1`.
  """

  alias Ineffective.Value

  @type label :: atom
  @type op :: atom | tuple
  @type key :: {op, head :: Value.t(), handled :: [label]}
  @type origin :: [{Ineffective.Core.site(), callee :: term}]
  @type t :: %{
          labels: %{(label | {:raise, module} | {:rethrow, term}) => origin},
          latent: %{key => {[Value.t()], origin}}
        }

  @exceptions [:raise, :throw, :exit]

  def none, do: %{labels: %{}, latent: %{}}

  @doc "The labels of effects that unwind the stack."
  def exceptions, do: @exceptions

  def label(label, origin), do: %{labels: %{label => origin}, latent: %{}}

  def latent(op, head, args, origin),
    do: %{labels: %{}, latent: %{{op, head, []} => {args, origin}}}

  @doc "Joins two sets. The origins of the first one are preferred."
  def join(left, right) do
    %{
      labels: Map.merge(right.labels, left.labels),
      latent:
        Map.merge(left.latent, right.latent, fn _key, {args1, origin}, {args2, _} ->
          {Enum.zip_with(args1, args2, &Value.join/2), origin}
        end)
    }
  end

  @doc "Whether two sets have the same effects, no matter where these come from."
  def equal?(left, right) do
    Map.keys(left.labels) == Map.keys(right.labels) and
      map_size(left.latent) == map_size(right.latent) and
      Enum.all?(left.latent, fn {key, {args, _}} ->
        match?(%{^key => {^args, _}}, right.latent)
      end)
  end

  @doc "Removes effects which are handled, such as exceptions which are caught."
  def handle(effects, []), do: effects

  def handle(effects, labels) do
    latent =
      for {{op, head, handled}, payload} <- effects.latent, reduce: none() do
        acc ->
          # Which types a function raises that is not known yet cannot be told apart.
          classes = Enum.filter(labels, &is_atom/1)
          key = {op, head, Enum.sort(Enum.uniq(classes ++ handled))}
          join(acc, %{labels: %{}, latent: %{key => payload}})
      end

    %{latent | labels: drop(effects.labels, labels)}
  end

  @doc "Removes labels. `:raise` includes exceptions of known type."
  def drop(labels, dropped) do
    labels = Map.drop(labels, dropped)

    if :raise in dropped,
      do: Map.reject(labels, &match?({{:raise, _}, _}, &1)),
      else: labels
  end

  @doc "The labels of raised exceptions with a known type."
  def raised_types(effects), do: for({{:raise, _} = type, _} <- effects.labels, do: type)

  @doc "Replaces labels of known exceptions by `:raise`."
  def forget_types(effects) do
    {types, labels} = Map.split_with(effects.labels, &match?({{:raise, _}, _}, &1))

    case Enum.min_by(types, fn {type, origin} -> {length(origin), type} end, fn -> nil end) do
      nil -> effects
      {_type, origin} -> %{effects | labels: Map.put_new(labels, :raise, origin)}
    end
  end

  @doc """
  Merges latent effects of the same kind that depend on the same parameter.

  This forgets on which part of the parameter they depend, and what is handled around only some
  of them.
  """
  def merge_latent(effects) do
    {on_parameters, latent} =
      Map.split_with(effects.latent, fn {{_, head, _}, _} ->
        match?([{:sym, root, _}] when elem(root, 0) in [:param, :returned], Map.keys(head))
      end)

    merged =
      on_parameters
      |> Enum.group_by(fn {{op, head, _}, _} -> {op, Value.merge_roots(head)} end)
      |> Enum.map(fn
        {_, [{key, payload}]} -> %{labels: %{}, latent: %{key => payload}}
        {{op, head}, group} -> merge_group(op, head, group)
      end)

    Enum.reduce(merged, %{effects | latent: latent}, &join(&2, &1))
  end

  defp merge_group(op, head, group) do
    handled =
      group
      |> Enum.map(fn {{_, _, handled}, _} -> handled end)
      |> Enum.reduce(fn left, right -> Enum.filter(left, &(&1 in right)) end)

    key = {op, head, handled}

    group
    |> Enum.map(fn {_, payload} -> %{labels: %{}, latent: %{key => payload}} end)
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
      join(effects, %{labels: Map.new(@exceptions, &{&1, origin}), latent: %{}})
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
      labels: Map.new(effects.labels, fn {label, origin} -> {label, fun.(origin)} end),
      latent: Map.new(effects.latent, fn {key, {args, origin}} -> {key, {args, fun.(origin)}} end)
    }
  end
end
