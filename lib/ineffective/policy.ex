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

  ## Callbacks

  A function which is given to another one may have to be more careful than the code around it. A
  rule for callbacks applies to functions given to the one it is for, and only while they run:

      {"MyApp.Repo.transaction/1", callbacks: [deny: [:net]]}

      # Fine.
      HTTP.post(order)
      Repo.transaction(fn -> Repo.insert(order) end)

      # Not in a transaction.
      Repo.transaction(fn -> HTTP.post(order) end)

  This is checked in the whole project, no matter what other rules say about the code which gives the
  callback. It only applies to a function with this name and number of arguments, so other variants
  need a rule of their own. As above, a callback which cannot be determined is denied, unless the rule
  allows this. One that was found in a message or in state has the effect `:hook`.
  """

  alias Ineffective.Native

  @uncertain Native.uncertain()

  @type pattern :: {:function, mfa} | {:module, module} | {:namespace, String.t()} | :any
  @type rule :: %{
          source: String.t(),
          pattern: pattern,
          allow: :all | [atom],
          deny: :all | [atom],
          callbacks: %{source: String.t(), allow: :all | [atom], deny: :all | [atom]} | nil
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
    options = validate!(source, options, allow: [], deny: [], callbacks: nil)
    pattern = parse_pattern!(source)

    if options[:callbacks] && not match?({:function, _}, pattern) do
      raise ArgumentError,
            "the rule for #{inspect(source)} has the option :callbacks, which only works for a function"
    end

    source
    |> parse_effects!(options, known)
    |> Map.merge(%{
      pattern: pattern,
      callbacks:
        options[:callbacks] &&
          parse_effects!(
            source,
            validate!(source, options[:callbacks], allow: [], deny: []),
            known
          )
    })
  end

  defp parse_rule!(other, _known) do
    raise ArgumentError,
          "expected a rule like {\"MyApp.Core.*\", deny: :all}, got: #{inspect(other)}"
  end

  defp validate!(source, options, defaults) do
    Keyword.validate!(options, defaults)
  rescue
    error in [ArgumentError, FunctionClauseError] ->
      reraise ArgumentError,
              "invalid rule for #{inspect(source)}: #{Exception.message(error)}",
              __STACKTRACE__
  end

  defp parse_effects!(source, options, known) do
    allow = effects!(source, options[:allow], known)
    deny = effects!(source, options[:deny], known)

    if contradictory?(allow, deny),
      do: raise(ArgumentError, "the rule for #{inspect(source)} both allows and denies an effect")

    %{source: source, allow: allow, deny: deny}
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
  def check(rules, id, effect),
    do: rules |> Enum.filter(&matches?(&1.pattern, id)) |> check_matching(effect)

  @doc "The functions with a rule for callbacks, as written there."
  @spec with_callbacks([rule]) :: [String.t()]
  def with_callbacks(rules), do: for(%{callbacks: %{source: source}} <- rules, do: source)

  @doc "Returns `:ok`, or the rule that denies an effect in a function given to `source`."
  @spec check_callback([rule], String.t(), atom) :: :ok | {:denied, rule}
  def check_callback(rules, source, effect) do
    rule = Enum.find(rules, &(&1.source == source))
    with {:denied, _} <- check_matching([rule.callbacks], effect), do: {:denied, rule}
  end

  defp check_matching(matching, effect) do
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
