defmodule Ineffective.Policy do
  @moduledoc """
  Declares which effects are allowed where.

  A policy is a list of rules, each with a pattern and the effects it allows or denies:

      [
        {"MyApp.Core.*", deny: :all, allow: [:raise]},
        {"MyApp.Core.Clock.now/0", allow: [:time]},
        {"MyApp.*", deny: [:os]}
      ]

  ## Patterns

    * `"MyApp.Core"` - a module
    * `"MyApp.Core.*"` - a module and all modules below it
    * `"MyApp.Core.total/1"` - a function
    * `"*"` - everything

  Erlang modules are written with a colon, as in `":my_module.run/1"`.

  ## Precedence

  Every effect is decided by the most specific rule which mentions it, so the order of rules does
  not matter. `:all` mentions every effect, and is overridden by an effect listed in the same rule.
  Effects not mentioned by any rule are allowed.

  Besides those listed in `Ineffective.Native`, a project can have effects of its own. See
  `Ineffective.Declaration`.

  The effects `:dynamic`, `:unavailable` and `:native` stand for effects which could not be
  determined. As these may be any others, they are denied wherever an effect is denied, unless a rule
  lists them. `:all` does not. What a rule says about `:dynamic` also applies to the other two, unless
  these are listed as well.
  """

  alias Ineffective.Native

  @uncertain Native.uncertain()

  @type pattern :: {:function, mfa} | {:module, module} | {:namespace, String.t()} | :any
  @type rule :: %{
          source: String.t(),
          pattern: pattern,
          allow: :all | [atom],
          deny: :all | [atom]
        }

  @doc "Validates rules. Raises `ArgumentError` if one is invalid or has an effect not in `known`."
  @spec parse!([{String.t(), keyword}], [atom]) :: [rule]
  def parse!(rules, known \\ Native.labels())

  def parse!(rules, known) when is_list(rules) do
    rules
    |> Enum.map(&parse_rule!(&1, known))
    |> Enum.sort_by(&specificity(&1.pattern), :desc)
    |> check_duplicates!()
  end

  def parse!(other, _known),
    do: raise(ArgumentError, "expected a list of rules, got: #{inspect(other)}")

  defp parse_rule!({source, options}, known) when is_binary(source) and is_list(options) do
    options =
      try do
        Keyword.validate!(options, allow: [], deny: [])
      rescue
        error in ArgumentError ->
          reraise ArgumentError,
                  "invalid rule for #{inspect(source)}: #{error.message}",
                  __STACKTRACE__
      end

    rule = %{
      source: source,
      pattern: parse_pattern!(source),
      allow: effects!(source, options[:allow], known),
      deny: effects!(source, options[:deny], known)
    }

    if contradictory?(rule.allow, rule.deny),
      do: raise(ArgumentError, "the rule for #{inspect(source)} both allows and denies an effect")

    rule
  end

  defp parse_rule!(other, _known) do
    raise ArgumentError,
          "expected a rule like {\"MyApp.Core.*\", deny: :all}, got: #{inspect(other)}"
  end

  defp contradictory?(:all, :all), do: true

  defp contradictory?(allow, deny) when is_list(allow) and is_list(deny),
    do: allow -- deny != allow

  defp contradictory?(_allow, _deny), do: false

  defp check_duplicates!(rules) do
    patterns = Enum.map(rules, & &1.pattern)

    case patterns -- Enum.uniq(patterns) do
      [] -> rules
      [pattern | _] -> raise ArgumentError, "there are several rules for #{inspect(pattern)}"
    end
  end

  @doc "Validates a list of effects, or `:all`."
  def effects!(_source, :all, _known), do: :all

  def effects!(source, effects, known) when is_list(effects) do
    case effects -- known do
      [] ->
        effects

      [unknown | _] ->
        raise ArgumentError,
              "unknown effect #{inspect(unknown)} for #{inspect(source)}, expected one of: " <>
                Enum.map_join(known, ", ", &inspect/1) <>
                ". Other effects need to be listed in the option :effects"
    end
  end

  def effects!(source, other, _known) do
    raise ArgumentError,
          "expected a list of effects or :all for #{inspect(source)}, got: #{inspect(other)}"
  end

  @doc "Parses a pattern. Raises `ArgumentError` if it is invalid."
  @spec parse_pattern!(String.t()) :: pattern
  def parse_pattern!("*"), do: :any

  def parse_pattern!(source) do
    cond do
      match =
          Regex.run(~r"^(:?[\w@]+(?:\.[\w@]+)*)\.([^\s.]+|\.\.\.?(?://)?)/(\d{1,3})$"u, source) ->
        [_, module, name, arity] = match
        {:function, {module!(module, source), String.to_atom(name), String.to_integer(arity)}}

      String.ends_with?(source, ".*") ->
        {:namespace, source |> String.trim_trailing(".*") |> module!(source) |> Atom.to_string()}

      true ->
        {:module, module!(source, source)}
    end
  end

  defp module!(":" <> name, _source) when name != "", do: String.to_atom(name)

  defp module!(name, source) do
    if name =~ ~r"^[A-Z]\w*(\.[A-Z]\w*)*$"u do
      Module.concat([name])
    else
      raise ArgumentError,
            "invalid pattern #{inspect(source)}, expected a module, function or namespace such as " <>
              ~s("MyApp.Core", "MyApp.Core.total/1" or "MyApp.Core.*")
    end
  end

  defp specificity({:function, _}), do: {3, 0}
  defp specificity({:module, _}), do: {2, 0}
  defp specificity({:namespace, prefix}), do: {1, String.length(prefix)}
  defp specificity(:any), do: {0, 0}

  defp matches?({:function, mfa}, id), do: mfa == id
  defp matches?({:module, module}, {module, _, _}), do: true
  defp matches?({:module, _}, _id), do: false
  defp matches?(:any, _id), do: true

  defp matches?({:namespace, prefix}, {module, _, _}) do
    name = Atom.to_string(module)
    name == prefix or String.starts_with?(name, prefix <> ".")
  end

  @doc "Whether any effect is denied in a function."
  @spec restricted?([rule], mfa) :: boolean
  def restricted?(rules, id) do
    matching = Enum.filter(rules, &matches?(&1.pattern, id))
    check_all(matching) != :ok or Enum.any?(@uncertain, &(check(rules, id, &1) != :ok))
  end

  @doc "Returns `:ok`, or the rule that denies an effect in a function."
  @spec check([rule], mfa, atom) :: :ok | {:denied, rule}
  def check(rules, id, effect) do
    matching = Enum.filter(rules, &matches?(&1.pattern, id))
    decision = Enum.find_value(matching, &decide(&1, effect))

    if effect in @uncertain,
      do: decision || Enum.find_value(matching, &decide(&1, :dynamic)) || check_all(matching),
      else: decision || :ok
  end

  # Besides the effects mentioned by a rule, there may always be others, for which `:other` stands.
  defp check_all(matching) do
    mentioned =
      for rule <- matching, effects when is_list(effects) <- [rule.allow, rule.deny], do: effects

    ([:other | Enum.concat(mentioned)] -- @uncertain)
    |> Enum.uniq()
    |> Enum.find_value(:ok, fn effect ->
      with :ok <- Enum.find_value(matching, :ok, &decide(&1, effect)), do: nil
    end)
  end

  defp decide(%{allow: allow, deny: deny} = rule, effect) do
    cond do
      is_list(allow) and effect in allow -> :ok
      is_list(deny) and effect in deny -> {:denied, rule}
      effect in @uncertain -> nil
      deny == :all -> {:denied, rule}
      allow == :all -> :ok
      true -> nil
    end
  end
end
