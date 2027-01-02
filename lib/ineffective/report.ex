defmodule Ineffective.Report do
  @moduledoc """
  Describes effects and where they come from.
  """

  alias Ineffective.{Effects, Value}

  @doc """
  Formats a function, or what stands for several ones, see `t:Ineffective.Solver.key/0`.
  """
  def function({:any_function, module, _arity}), do: "any function of #{inspect(module)}"
  def function({:any_module, name, arity}), do: "#{name}/#{arity} of any module"
  def function({:any_struct, name, arity}), do: "#{name}/#{arity} for any struct"

  def function({module, {:fn, name, arity, _}, _}),
    do: "a function in " <> function({module, name, arity})

  def function({module, name, arity}), do: Exception.format_mfa(module, name, arity)

  @doc """
  Describes the inferred effects of a function in several lines.
  """
  @spec signature(mfa, Effects.t()) :: String.t()
  def signature(id, effects) do
    labels =
      case effects.labels |> Map.keys() |> Enum.sort() do
        [] -> "none"
        labels -> Enum.map_join(labels, ", ", &inspect/1)
      end

    latent =
      effects.latent
      |> Enum.flat_map(fn {{op, head, handled}, {args, _}} ->
        for symbol <- symbols(head, args), do: latent(op, symbol) <> handled(handled)
      end)
      |> Enum.uniq()
      |> Enum.sort()

    details =
      if latent != [], do: ["\n  and those of:" | Enum.map(latent, &"\n    - #{&1}")], else: []

    IO.iodata_to_binary([function(id), "\n  effects: ", labels | details])
  end

  defp handled(handled) do
    case (handled -- Effects.exceptions()) -- Effects.only_marks(handled) do
      [] -> ""
      handled -> ", except for " <> Enum.map_join(handled, ", ", &handled_effect/1)
    end
  end

  defp handled_effect({:in_process, effect}), do: "#{inspect(effect)} in the same process"
  defp handled_effect(effect), do: inspect(effect)

  # Effects of functions in what is returned by a module have all that is returned as an argument.
  defp symbols(%{opaque: _}, args) do
    for {:returned, _, _} = returned <- Value.capabilities({:values, args}),
        symbol <- Map.keys(Value.symbol(returned)),
        do: symbol
  end

  defp symbols(head, _args), do: Map.keys(head)

  defp latent(op, {:sym, root, path}) do
    subject = subject(root, path)

    case op do
      :apply ->
        "calling #{subject}"

      {:remote, name} ->
        "#{name} in the module given by #{subject}"

      :apply_mfa ->
        "any function in the module given by #{subject}"

      {:apply_name, module} ->
        "the function of #{inspect(module)} named by #{subject}"

      {:dispatch, protocol, name} ->
        "#{inspect(protocol)}.#{name} for #{subject}"

      {:dispatch_struct, protocol, name} ->
        "#{inspect(protocol)}.#{name} for a struct of type #{subject}"

      op when op in [:reach, :reach_known, :reach_assumed] ->
        "functions found in #{subject}"
    end
  end

  defp subject(root, path) do
    root =
      case root do
        {:param, index} ->
          "argument #{index + 1}"

        {:returned, index, _op} ->
          "what is returned by something in argument #{index + 1}"

        {:result, op, head} ->
          "the result of (" <> Enum.map_join(Map.keys(head), " or ", &latent(op, &1)) <> ")"
      end

    List.foldr(path, root, fn
      {:elem, index}, acc -> "element #{index} of #{acc}"
      {:elem, index, _size, _tag}, acc -> "element #{index} of #{acc}"
      {:key, key}, acc -> "#{inspect(key)} of #{acc}"
      :head, acc -> "the elements of #{acc}"
      :tail, acc -> "the tail of #{acc}"
      {filter, _}, acc when filter in [:type, :not_type] -> acc
      {:tag, tag}, acc -> "the one for #{inspect(tag)} in #{acc}"
      :any, acc -> "the contents of #{acc}"
      :deep, acc -> "anything in #{acc}"
    end)
  end

  @doc """
  Explains how a function comes to have an effect, with one line per call.
  """
  @spec explain(mfa, Effects.origin()) :: String.t()
  def explain(id, origin) do
    {lines, _} =
      Enum.map_reduce(origin, id, fn {site, callee}, caller ->
        next = if callable?(callee), do: callee, else: caller
        {"  #{function(caller)} #{callee(callee)}#{location(site)}", next}
      end)

    Enum.join(lines, "\n")
  end

  defp callable?({:any_function, _module, _arity}), do: true
  defp callable?({module, _name, arity}) when is_atom(module) and is_integer(arity), do: true
  defp callable?(_callee), do: false

  defp callee(:provided),
    do: "calls a function or protocol for something found in a message or in state"

  defp callee(:receive), do: "receives a message"
  defp callee(:declared), do: "is declared to have the effect"
  defp callee(:reraise), do: "raises an exception again"
  defp callee({:latent, _op}), do: "calls something given as an argument"
  defp callee({:assumed, id}), do: "calls #{function(id)}, which is assumed to have the effect"

  defp callee({:unavailable, module}),
    do: "calls #{inspect(module)}, which does not exist or has no debug info"

  defp callee({:unknown, reason}), do: unknown(reason)
  defp callee(id), do: "calls #{function(id)}"

  defp unknown(:apply_mfa), do: "calls a module that cannot be determined"
  defp unknown(:apply), do: "calls a function that cannot be determined"
  defp unknown({:apply_name, module}), do: "calls an unknown function of #{inspect(module)}"

  defp unknown({:any_module, name, arity}),
    do: "calls #{name}/#{arity} of a module that cannot be determined"

  defp unknown({:any_struct, name, arity}),
    do: "calls #{name}/#{arity} for a struct that cannot be determined"

  defp unknown(name), do: "uses the unknown primitive #{inspect(name)}"

  defp location({nil, _line}), do: ""
  defp location({file, line}), do: " (#{file}:#{line})"
end
