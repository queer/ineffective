defmodule Ineffective do
  @moduledoc """
  Compile-time effect inference and checking for unmodified Elixir code.

  Every function has an *effect signature*: a set of effects such as `:io` or `:net` (see
  `Ineffective.Native` for all of them), and the effects it takes over from its arguments.
  Signatures are inferred from compiled modules. No annotations are needed. For a few functions of
  Elixir and Erlang they are assumed by default, see `Ineffective.Assumptions`.

  What a project declares is a policy, which allows or denies effects in parts of its code. See
  `Ineffective.Policy` for its format and `Mix.Tasks.Compile.Ineffective` for how to enable it.
  Projects can also have effects of their own, see `Ineffective.Declaration`.

  ## How it works

    1. `Ineffective.Core` turns the debug info of a module into a small functional language.
    2. `Ineffective.Eval` interprets a function with abstract values (`Ineffective.Value`) and
       collects its effects (`Ineffective.Effects`).
    3. `Ineffective.Call` resolves calls, including those of functions and modules that are only
       known by the caller.
    4. `Ineffective.Solver` repeats this until the signatures of all functions are stable.
    5. `Ineffective.Policy` decides whether the effects are allowed.
  """

  alias Ineffective.{Assumptions, Beam, Cache, Declaration, Effects, Policy, Solver}

  @type violation :: %{
          function: mfa,
          effect: Effects.label(),
          rule: Policy.rule(),
          callback?: boolean,
          origin: Effects.origin(),
          site: Ineffective.Core.site()
        }

  # Functions added by the compiler, which are not worth checking.
  @generated [
    __impl__: 1,
    __info__: 1,
    __protocol__: 1,
    __struct__: 0,
    __struct__: 1,
    behaviour_info: 1,
    impl_for: 1,
    impl_for!: 1,
    module_info: 0,
    module_info: 1
  ]

  @doc "Allows to declare effects in a module. See `Ineffective.Declaration`."
  defmacro __using__(options) do
    quote do
      use Ineffective.Declaration, unquote(options)
    end
  end

  @doc """
  Infers the effects of functions.

  Functions that do not exist are missing in the result.

  ## Options

    * `:modules` - a list of `{name, binary}` with modules which are not in the code path
    * `:assume` - a list of `{pattern, effects}` for functions or modules whose effects should not
      be inferred when they are called, with patterns as described in `Ineffective.Policy`. This is
      useful for native code. See `Ineffective.Assumptions` for what else is assumed.
    * `:default_assumptions` - whether to use those in `Ineffective.Assumptions` as well, which is
      the default
    * `:effects` - a keyword list with the effects of a project and patterns for functions which
      have them, in addition to their other ones. See `Ineffective.Declaration`.
    * `:handles` - the same for functions which handle an effect, so that callers do not have it
    * `:handles_in_process` - the same for functions which only do so in the process calling them
    * `:applications` - the applications which the code uses at runtime. Those they depend on are
      added. When a function is called on a module which is only known at runtime, it can be any
      module of these. All modules in the code path are considered by default, which includes Mix.
  """
  @spec infer([mfa], keyword) :: %{mfa => Effects.t()}
  def infer(functions, options \\ []) do
    modules = functions |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    with_beam(modules, options, fn beam, assumed, declared ->
      functions = Enum.filter(functions, &Beam.function?(beam, &1))
      %{summaries: summaries} = Solver.run(beam, functions, assumed, declared)
      Map.new(functions, &{&1, Effects.forget_details(summaries[&1].effects)})
    end)
  end

  @doc """
  Checks all public functions of the given modules against a list of rules.

  If several functions have an effect for the same reason, only the one closest to it is reported.
  Accepts the same options as `infer/2`, and `:cache`, the path of a file to keep summaries in. See
  `Ineffective.Cache`.
  """
  @spec check([module], [{String.t(), keyword}], keyword) :: [violation]
  def check(modules, rules, options \\ []) do
    known = Declaration.known(options[:effects] || [])
    rules = Policy.parse!(rules, known)
    {cache, options} = Keyword.pop(options, :cache)

    callbacks = Policy.with_callbacks(rules)

    with_beam(modules, options, callbacks, fn beam, assumed, declared ->
      Enum.each(modules, &Declaration.validate!(beam, &1, known))

      functions =
        for module <- modules,
            id <- public_functions(beam, module),
            # Callbacks can be given anywhere.
            callbacks != [] or Policy.restricted?(rules, id),
            do: id

      summaries = summaries(beam, functions, modules, {assumed, declared}, cache)

      violations =
        for id <- functions,
            {effect, origin} <- Effects.forget_details(summaries[id].effects).labels,
            {:denied, rule} <- [Policy.check(rules, id, effect)] do
          site = blame(id, effect, origin, rules)

          %{
            function: id,
            effect: effect,
            rule: rule,
            callback?: false,
            origin: origin,
            site: site
          }
        end

      (violations ++ callback_violations(summaries, modules, rules))
      |> Enum.sort_by(&{length(&1.origin), &1.function})
      |> Enum.uniq_by(&{&1.effect, &1.site, &1.callback?})
      |> Enum.sort_by(&{&1.site, &1.effect})
    end)
  end

  # These are found in the function which gives the callback, be it private or anonymous.
  defp callback_violations(summaries, modules, rules) do
    modules = MapSet.new(modules)

    for {key, summary} <- summaries,
        {module, name, arity} <- [definition(key)],
        module in modules,
        {source, effect, origin} <- Effects.during(summary.effects),
        {:denied, rule} <- [Policy.check_callback(rules, source, effect)] do
      %{
        function: {module, name, arity},
        effect: effect,
        rule: rule,
        callback?: true,
        origin: origin,
        site: origin |> hd() |> elem(0)
      }
    end
  end

  defp definition({:variant, id, _selection}), do: definition(id)
  defp definition({module, {:fn, name, arity, _label}, _arity}), do: {module, name, arity}
  defp definition({kind, _, _}) when kind in [:any_module, :any_struct, :any_function], do: nil
  defp definition({_module, _name, _arity} = id), do: id
  defp definition({:reach, _key}), do: nil

  defp summaries(beam, functions, _modules, {assumed, declared}, nil),
    do: Solver.run(beam, functions, assumed, declared).summaries

  defp summaries(beam, functions, modules, {assumed, declared} = configuration, cache) do
    known = Cache.load(cache, beam, modules, configuration)
    result = Solver.run(beam, functions, assumed, declared, known)
    Cache.store(cache, beam, modules, configuration, functions, known, result)
  end

  @doc "The exported functions of a module that are neither macros nor generated by the compiler."
  @spec public_functions(Beam.t(), module) :: [mfa]
  def public_functions(beam, module) do
    for {name, arity} <- Beam.exports(beam, module),
        not generated?(name, arity),
        id = {module, name, arity},
        # The implementations of a protocol are checked instead.
        not Beam.protocol_function?(beam, id),
        do: id
  end

  @doc false
  # Macros run at compile time.
  def generated?(name, arity),
    do: {name, arity} in @generated or String.starts_with?(Atom.to_string(name), "MACRO-")

  # The last call which leads to the effect and is made where the effect is denied.
  defp blame(id, effect, origin, rules) do
    callers = [id | Enum.map(origin, &elem(&1, 1))]

    origin
    |> Enum.zip(callers)
    |> Enum.filter(fn {_, caller} -> denied?(rules, caller, effect) end)
    |> List.last()
    |> then(fn {{site, _callee}, _caller} -> site end)
  end

  defp denied?(rules, {module, {:fn, name, arity, _label}, _arity}, effect),
    do: denied?(rules, {module, name, arity}, effect)

  defp denied?(rules, {module, name, arity}, effect) when is_atom(module) and is_integer(arity),
    do: Policy.check(rules, {module, name, arity}, effect) != :ok

  defp denied?(_rules, _unknown, _effect), do: false

  defp with_beam(modules, options, callbacks \\ [], fun) do
    options =
      Keyword.validate!(options,
        modules: [],
        assume: [],
        default_assumptions: true,
        effects: [],
        handles: [],
        handles_in_process: [],
        applications: nil
      )

    known = Declaration.known(options[:effects])
    assumed = assumptions(options[:assume], options[:default_assumptions], known)
    beam = Beam.new(options[:modules])

    beam =
      if options[:applications],
        do: Beam.limit_to(beam, options[:applications], modules),
        else: beam

    # Of the others, it is not known yet which ones are needed.
    Beam.read_all(beam, modules)
    beam = Beam.read_ahead(beam)

    try do
      fun.(beam, assumed, Declaration.parse!(beam, options, callbacks))
    after
      Beam.delete(beam)
    end
  end

  defp assumptions(assume, default?, known) do
    assumed = Map.new(assume, &parse_assumption!(&1, known))
    default = if default?, do: Assumptions.default(), else: []

    for assumption <- default,
        {target, effects} = parse_assumption!(assumption, known),
        not is_map_key(assumed, target),
        # What is assumed about a function takes precedence over what is assumed about its module.
        not (is_tuple(target) and is_map_key(assumed, elem(target, 0))),
        into: assumed,
        do: {target, effects}
  end

  defp parse_assumption!({source, effects}, known),
    do: parse_assumption!({source, effects, []}, known)

  defp parse_assumption!({source, effects, options}, known)
       when options in [[], [leaf: true], [leaf: false]] do
    case {Policy.parse_pattern!(source), Policy.effects!(source, effects, known)} do
      {{kind, target}, effects} when kind in [:function, :module] and is_list(effects) ->
        {target, {effects, options[:leaf] == true}}

      _ ->
        invalid_assumption!(source)
    end
  end

  defp parse_assumption!(other, _known), do: invalid_assumption!(other)

  defp invalid_assumption!(assumption) do
    raise ArgumentError,
          "invalid assumption #{inspect(assumption)}, expected a module or function, a list of " <>
            "effects, and optionally `leaf: true`"
  end
end
