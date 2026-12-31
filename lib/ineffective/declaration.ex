defmodule Ineffective.Declaration do
  @moduledoc """
  Effects which are declared instead of inferred.

  Some effects are a matter of meaning, such as charging a customer or reading personal data. They
  are declared where they occur, and from there on treated like any other: callers have them as
  well, and rules allow or deny them.

  ## In code

      defmodule Shop.Billing do
        use Ineffective

        @effect :billing
        def charge(card, amount), do: ...

        @effect [:billing, :personal_data]
        def refund(customer), do: ...
      end

  This adds to the effects which are inferred for the function. It works for private functions as
  well, but not for macros. In Erlang, the same is written as

      -ineffective({{charge, 2}, [billing], []}).

  The declaration is only kept as an attribute of the compiled module, so the module does not depend
  on this library at run time.

  ## In the configuration

  Code which cannot be changed is given by patterns, as described in `Ineffective.Policy`. For a
  module or namespace, this means all of its public functions:

      ineffective: [
        effects: [
          billing: ["Stripe.*", "Shop.Legacy.pay/2"],
          personal_data: []
        ],
        rules: [
          {"Shop.*", deny: [:billing]},
          {"Shop.Billing", allow: [:billing]}
        ]
      ]

  All effects used by a project are listed there, even without a pattern. Everything else is taken
  for a typo. Effects declared by a dependency always propagate and are denied by `deny: :all`, but
  need to be listed for a rule to mention them.

  Declarations for pure built-in functions are not reliable: the compiler evaluates some of their
  calls itself, like `is_map_key(%{}, :a)`, and removes others if the result is not used.

  ## Handling effects

  A function may take care of an effect, so that its callers do not have it anymore. This includes
  the effects of functions it is given:

      @handles :in_transaction
      def transaction(fun), do: Repo.transaction(fun)

  Now everything with the effect `:in_transaction` must be called in a transaction, if it is denied
  elsewhere. In the configuration, this is `handles: [in_transaction: ["Shop.Repo.transact/2"]]`.
  In Erlang, handled effects are the last element of the attribute.

  Any effect can be handled, unless it stands for unknown ones, like `:dynamic`. That it really is
  taken care of cannot be verified, so this is as much a matter of trust as `:assume`.

  ### Other processes

  `@handles` promises to take care of an effect wherever it happens, even in a process which is
  started by a function that is given, and even if this process lives longer than the call. A
  database transaction does not do that: it belongs to the process which opened it. So the example
  above should be

      @handles_in_process :in_transaction
      def transaction(fun), do: Repo.transaction(fun)

  Now the effect is only handled in the process which calls the function. It is still there for a
  function which runs in another process, or may do so because it is sent in a message, stored
  somewhere, or given to code which is not known. Such a process has to open its own transaction.

  This is available for effects of a project's own. In the configuration, it is the option
  `:handles_in_process`. In Erlang, it is written as `{in_process, in_transaction}`.
  """

  alias Ineffective.{Beam, Core, Effects, Native, Policy}

  @type effects :: [atom]
  @type handled :: [Effects.handled()]
  @type t :: %{mfa => {effects, handled}}

  ## In code

  @attributes [:effect, :handles, :handles_in_process]

  @doc false
  defmacro __using__(_options) do
    quote do
      for attribute <- unquote(@attributes),
          do: Module.register_attribute(__MODULE__, attribute, accumulate: true)

      Module.register_attribute(__MODULE__, :ineffective, accumulate: true, persist: true)
      @on_definition unquote(__MODULE__)
      @before_compile unquote(__MODULE__)
    end
  end

  @doc false
  def __on_definition__(env, kind, name, args, _guards, _body) do
    case take_attributes(env.module) do
      [[], [], []] ->
        :ok

      [effects, handled, in_process] when kind in [:def, :defp] ->
        handled = handled ++ in_process(in_process)
        declaration = {{name, length(args)}, effects, handled}
        Module.put_attribute(env.module, :ineffective, declaration)

      _ ->
        error!(env, "@effect and @handles only work for functions, but #{name} is a macro")
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    if take_attributes(env.module) != [[], [], []],
      do: error!(env, "@effect or @handles is not followed by a function")
  end

  defp in_process(effects), do: Enum.map(effects, &{:in_process, &1})

  defp take_attributes(module) do
    for attribute <- @attributes do
      effects = module |> Module.delete_attribute(attribute) |> List.flatten()

      if not Enum.all?(effects, &is_atom/1) do
        raise ArgumentError,
              "expected @#{attribute} to be an atom or a list of atoms, got: #{inspect(effects)}"
      end

      effects
    end
  end

  defp error!(env, message),
    do: raise(CompileError, file: env.file, line: env.line, description: message)

  ## In the configuration

  @doc "All effects known to a configuration."
  @spec known(keyword) :: [atom]
  def known(effects) do
    if not Keyword.keyword?(effects),
      do: raise(ArgumentError, "expected a keyword list of effects, got: #{inspect(effects)}")

    names = Keyword.keys(effects)

    if :all in names,
      do: raise(ArgumentError, ":all stands for all effects and cannot be declared")

    Enum.uniq(Native.labels() ++ names)
  end

  @doc """
  Finds the functions with declared effects in a configuration.

  `options` are `:effects`, `:handles` and `:handles_in_process`. `callbacks` are the functions with a
  rule for callbacks, whose effects are to be marked. Raises `ArgumentError` if a function or module
  does not exist, as the effect would be missed.
  """
  @spec parse!(Beam.t(), keyword, [String.t()]) :: t
  def parse!(beam, options, callbacks) do
    known = known(options[:effects])
    handled!(:handles, options, known -- Native.uncertain())
    handled!(:handles_in_process, options, known -- Native.labels())

    declared =
      for({effect, id} <- functions!(beam, options[:effects]), do: {id, {[effect], []}}) ++
        for({effect, id} <- functions!(beam, options[:handles]), do: {id, {[], [effect]}}) ++
        for {effect, id} <- functions!(beam, options[:handles_in_process]) do
          {id, {[], in_process([effect])}}
        end ++
        for {rule, id} <- functions!(beam, for(source <- callbacks, do: {source, [source]})) do
          {id, {[], [{:during, rule}]}}
        end

    Enum.reduce(declared, %{}, fn {id, declaration}, all ->
      Map.update(all, id, declaration, &merge(&1, declaration))
    end)
  end

  defp handled!(option, options, allowed) do
    handles = options[option]

    if not Keyword.keyword?(handles),
      do: raise(ArgumentError, "expected a keyword list of effects, got: #{inspect(handles)}")

    Policy.effects!("the option #{inspect(option)}", Keyword.keys(handles), allowed)
  end

  defp functions!(beam, option) do
    for {effect, sources} <- option,
        source <- patterns!(effect, sources),
        id <- matching!(beam, source),
        called <- Enum.uniq([id, compiled!(id, source)]),
        do: {effect, called}
  end

  defp patterns!(effect, sources) do
    if is_list(sources) and Enum.all?(sources, &is_binary/1) do
      sources
    else
      raise ArgumentError,
            "expected a list of modules or functions with the effect #{inspect(effect)}, got: " <>
              inspect(sources)
    end
  end

  defp matching!(beam, source) do
    functions =
      case Policy.parse_pattern!(source) do
        {:function, {module, _, _} = id} -> Enum.filter(functions(beam, module), &(&1 == id))
        {:module, module} -> functions(beam, module)
        {:namespace, prefix} -> beam |> Beam.below(prefix) |> Enum.flat_map(&functions(beam, &1))
        :any -> raise ArgumentError, "an effect cannot be declared for all functions"
      end

    if functions == [] do
      raise ArgumentError,
            "cannot declare an effect for #{inspect(source)}, which has no public functions " <>
              "or does not exist"
    end

    functions
  end

  # The compiler replaces some calls. If nothing is left of one, its effects would be lost.
  defp compiled!({module, name, arity} = id, source) do
    Core.compiled(id) ||
      raise ArgumentError,
            "cannot declare an effect for #{inspect(source)}, because calls of " <>
              "#{Exception.format_mfa(module, name, arity)} do not exist after compilation"
  end

  defp functions(beam, module) do
    for {name, arity} <- Beam.defined(beam, module),
        not Ineffective.generated?(name, arity),
        do: {module, name, arity}
  end

  ## During inference

  @doc "The effects a function is declared to have and to handle."
  @spec get(t, Beam.t(), Ineffective.Core.id()) :: {effects, handled}
  def get(declared, beam, id) do
    case declared do
      %{^id => declaration} -> merge(declaration, Beam.declared(beam, id))
      %{} -> Beam.declared(beam, id)
    end
  end

  @doc "Applies a declaration to the inferred effects of a function."
  @spec apply_to(Effects.t(), {effects, handled}, Effects.origin()) :: Effects.t()
  def apply_to(inferred, {effects, handled}, origin) do
    marks = Effects.only_marks(handled)

    inferred
    |> Effects.handle(handled -- marks)
    |> Effects.mark_latent(marks)
    |> Effects.join(%{Effects.none() | labels: Map.new(effects, &{&1, origin})})
  end

  @doc "Raises `ArgumentError` if the code of a module declares unknown effects."
  @spec validate!(Beam.t(), module, [atom]) :: :ok
  def validate!(beam, module, known) do
    for declaration <- Beam.declarations(beam, module) do
      case declaration do
        {{name, arity}, effects, handled} when is_list(effects) and is_list(handled) ->
          source = Exception.format_mfa(module, name, arity)
          in_process = for {:in_process, effect} <- handled, do: effect
          Policy.effects!(source, effects, known)
          Policy.effects!(source, in_process, known -- Native.labels())
          Policy.effects!(source, handled -- in_process(in_process), known -- Native.uncertain())

        _ ->
          raise ArgumentError,
                "invalid attribute :ineffective in #{inspect(module)}: #{inspect(declaration)}"
      end
    end

    :ok
  end

  defp merge({effects, handled}, {more_effects, more_handled}),
    do: {Enum.uniq(effects ++ more_effects), Enum.uniq(handled ++ more_handled)}
end
