defmodule Ineffective.Report do
  @moduledoc """
  Describes effects and where they come from.
  """

  alias Ineffective.Effects

  @doc "Formats a function."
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
      |> Enum.map(fn {{op, head, handled}, _} -> latent(op, head) <> handled(handled) end)
      |> Enum.uniq()
      |> Enum.sort()

    details =
      if latent != [], do: ["\n  and those of:" | Enum.map(latent, &"\n    - #{&1}")], else: []

    IO.iodata_to_binary([function(id), "\n  effects: ", labels | details])
  end

  defp handled(handled) do
    case handled -- Effects.exceptions() do
      [] -> ""
      handled -> ", except for " <> Enum.map_join(handled, ", ", &inspect/1)
    end
  end

  defp latent(op, head) do
    [{:sym, root, path}] = Map.keys(head)
    subject = subject(root, path)

    case op do
      :apply ->
        "calling #{subject}"

      {kind, name} when kind in [:remote, :callback] ->
        "#{name} in the module given by #{subject}"

      :apply_mfa ->
        "any function in the module given by #{subject}"

      {:apply_name, module} ->
        "the function of #{inspect(module)} named by #{subject}"

      {:dispatch, protocol, name} ->
        "#{inspect(protocol)}.#{name} for #{subject}"

      {:dispatch_struct, protocol, name} ->
        "#{inspect(protocol)}.#{name} for a struct of type #{subject}"

      {:callbacks, _behaviour} ->
        "the callbacks of the module given by #{subject}"

      op when op in [:start_children, :start_child] ->
        "starting the children given by #{subject}"

      op when op in [:reach, :reach_known] ->
        "functions found in #{subject}"
    end
  end

  defp subject(root, path) do
    root =
      case root do
        {:param, index} ->
          "argument #{index + 1}"

        {:result, op, head} ->
          "the result of (" <> latent(op, head) <> ")"
      end

    List.foldr(path, root, fn
      {:elem, index}, acc -> "element #{index} of #{acc}"
      {:key, key}, acc -> "#{inspect(key)} of #{acc}"
      :head, acc -> "the elements of #{acc}"
      :tail, acc -> "the tail of #{acc}"
      {filter, _}, acc when filter in [:type, :not_type] -> acc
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

  defp callable?({module, _name, arity}) when is_atom(module) and is_integer(arity), do: true
  defp callable?(_callee), do: false

  defp callee(:receive), do: "receives a message"
  defp callee(:declared), do: "is declared to have the effect"
  defp callee(:reraise), do: "raises an exception again"
  defp callee({:latent, _op}), do: "calls something given as an argument"
  defp callee({:unknown, reason}), do: unknown(reason)
  defp callee(id), do: "calls #{function(id)}"

  defp unknown(:value), do: "calls a function that cannot be determined"
  defp unknown(:depth), do: "has too many nested callbacks to be analysed"
  defp unknown(:child), do: "starts a child in a way only the supervisor knows"
  defp unknown(:nif_start), do: "is implemented in native code"
  defp unknown(:apply_mfa), do: "calls a module that cannot be determined"
  defp unknown({:apply_name, module}), do: "calls an unknown function of #{inspect(module)}"
  defp unknown({:callbacks, _}), do: "uses a callback module that cannot be determined"

  defp unknown({:remote, name, arity}),
    do: "calls #{name}/#{arity} in a module that cannot be determined"

  defp unknown({:module, module}),
    do: "calls #{inspect(module)}, which is unavailable or has no debug info"

  defp unknown({_, _, _} = id), do: "calls #{function(id)}, which is not defined"
  defp unknown(name), do: "uses the unknown primitive #{inspect(name)}"

  defp location({nil, _line}), do: ""
  defp location({file, line}), do: " (#{file}:#{line})"
end
