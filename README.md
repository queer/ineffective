# Ineffective

Compile-time effect checking for Elixir. It works on unmodified code: effects are inferred from
compiled modules, and a policy in `mix.exs` says which ones are allowed where.

```elixir
def project do
  [
    app: :shop,
    compilers: Mix.compilers() ++ [:ineffective],
    ineffective: [
      rules: [
        {"Shop.Pricing", deny: :all, allow: [:raise, :state]},
        {"Shop.Catalog.*", deny: [:net, :fs]}
      ]
    ],
    deps: [{:ineffective, github: "queer/ineffective", runtime: false}]
  ]
end
```

```
$ mix compile
error: Shop.Pricing.label/1 has the effect :fs, which is denied by the rule for "Shop.Pricing"

  Shop.Pricing.label/1 calls Shop.Audit.log/1 (lib/shop.ex:45)
  Shop.Audit.log/1 calls Shop.Audit.write/1 (lib/audit.ex:2)
  Shop.Audit.write/1 calls File.write!/2 (lib/audit.ex:3)
  ...
```

To see effects without a policy:

```
$ mix ineffective Enum.map/2
Enum.map/2
  effects: none
  and those of:
    - Enumerable.reduce for argument 1
    - calling argument 2

$ mix ineffective --explain "Shop.*"
```

## Effects

| Effect | Meaning |
| --- | --- |
| `:io` | console, IO devices, logging |
| `:fs` | file system |
| `:net` | network, other nodes |
| `:os` | environment variables, external programs, halting the VM |
| `:process` | starting, linking, monitoring, naming or inspecting processes |
| `:message` | sending, receiving or waiting for messages |
| `:state` | ETS, process dictionary, application environment, ... |
| `:time` | clocks, sleeping |
| `:random` | randomness, unique references |
| `:code` | loading or evaluating code |
| `:telemetry` | running handlers of `:telemetry` events, whatever these do |
| `:raise`, `:throw`, `:exit` | exceptions raised on purpose and not caught |
| `:dynamic` | cannot be determined |

Rules match a module, a namespace (`"Shop.*"`), a function (`"Shop.Clock.now/0"`) or everything
(`"*"`). The most specific rule that mentions an effect decides. `:dynamic` is denied wherever any
effect is denied, unless a rule lists it. See `Ineffective.Policy`.

## Effects of your own

Some effects are a matter of meaning, like charging a customer. Declare where they happen, and
callers have them as well, however far away they are:

```elixir
defmodule Shop.Billing do
  use Ineffective

  @effect :billing
  def charge(card, amount), do: ...
end
```

```elixir
ineffective: [
  # All effects of the project, with functions, modules or namespaces that have them but cannot be
  # changed.
  effects: [billing: ["Stripe.*"], in_transaction: []],
  rules: [
    {"Shop.*", deny: [:billing, :in_transaction]},
    {"Shop.Billing", allow: [:billing]},
    {"Shop.Accounts", allow: [:in_transaction]}
  ]
]
```

```
error: Shop.Cart.checkout/1 has the effect :billing, which is denied by the rule for "Shop.*"

  Shop.Cart.checkout/1 calls Shop.Billing.charge/2 (lib/cart.ex:8)
  Shop.Billing.charge/2 is declared to have the effect (lib/billing.ex:5)
```

A function can also handle an effect, so that its callers do not have it. With `:in_transaction`
denied everywhere but in the module of `lock/1`, other modules can only use it in a function given to
`transaction/1`:

```elixir
@effect :in_transaction
def lock(account), do: ...

@handles :in_transaction
def transaction(fun), do: Shop.Repo.transaction(fun)
```

`use Ineffective` is only needed in modules which declare something. It leaves nothing to run, but
the library has to be there in every environment the project is compiled in. See
`Ineffective.Declaration` for details.

## What is followed

- Calls through any number of functions, modules, dependencies, Elixir and OTP.
- Functions passed as arguments, captured, returned, or stored in data. `Enum.map/2` has the effects
  of the function it is given, separately for every caller.
- Modules in variables, arguments, attributes and structs, `apply/3`, and `apply(Known, name, args)`
  with an unknown name.
- Supervisors: starting one has the effects of starting its children, if these are written in the
  code.
- Protocols: the implementation for a known type, otherwise all that could be meant.
- `try`, `catch`, `rescue`: a caught exception is no effect. `rescue KeyError` only catches what is
  known to be a `KeyError`.
- Patterns and guards, as far as the values they test are known.
- Functions run by tasks, agents, and new processes, and callbacks of a `GenServer` being started.

An effect that depends on an argument of a public function is part of its signature, but no
violation. It counts where the function is called with an argument that has the effect.

## Boundaries

`assume` sets the effects of modules or functions instead of inferring them. This is needed for
native code, and useful for libraries which decide at run time what to call. With Ecto and Phoenix:

```elixir
ineffective: [
  rules: [...],
  assume: [
    {"Shop.Repo", [:net, :raise]},
    # The adapter, schema and type modules are only known at run time.
    {"Ecto.Queryable", []},
    {"Ecto.Changeset", [:raise]},
    # Event handlers are attached at run time.
    {":telemetry", []}
  ]
]
```

Assumed functions are taken not to call functions they are given.

## Limits

A result is wrong if one of these does not hold:

- The table of built-in functions in `Ineffective.Trusted` and the typespecs of Elixir and OTP are
  correct. Typespecs of other code are not used.
- Data that comes from messages, ETS and the like is a plain collection where it is enumerated, and
  does not contain functions or modules to call. Calling such a value directly is `:dynamic`.
- Declarations are right: a function has the effects declared for it, and takes care of those it
  `@handles`.
- `inspect/2`, exception messages and callbacks of exceptions are pure, and so are calendars,
  `Access` implementations and registries in `{:via, module, name}` which are not known.
- `GenServer.call/2` and similar only have the effects of talking to a process, such as `:message`.
  What the server does in response is not attributed to the caller.
- Handlers of `:telemetry` events are attached at run time. Emitting an event has the effect
  `:telemetry`, which does not include what they do.
- A function like `__schema__/1`, called on an unknown module, belongs to one of the modules that are
  there when checking.
- A handler does not pass `:erlang.raise/3` either what it caught or some unknown exception. The type
  of the latter is missed, which matters if an outer `rescue` selects by type.

Also:

- Failures any expression can have are not tracked, such as a failed match, or an error raised by
  Elixir and OTP for an invalid argument. Their functions ending in `!` do have the effect `:raise`.
- `File.stream!/1` and `IO.stream/0` have their effects where the stream is created.
- Macros are not checked, but the code they generate is.
- Modules compiled without debug info are `:dynamic`. Mix includes it by default.

## Cost

Only functions with a rule that denies something are analysed, together with all they call. Results
for dependencies are kept in `_build` until one of them changes.

A small Phoenix and Ecto application with the assumptions above takes about 2 seconds after a
change, and less than one if nothing has changed. Without assumptions, following `Repo.all/1` into
Ecto's query planner takes minutes the first time.

All public functions of Phoenix, LiveView, Plug, Ecto with its adapters, Oban, Req and the libraries
they use have been analysed without assumptions: 27 applications with about 6,200 functions. Most
take seconds, the ones calling Ecto's or Finch's internals up to four minutes. 26% of the functions
are `:dynamic`, mainly because of functions and modules kept in processes or ETS, adapters and types
chosen at run time, native code and macro helpers.

## Development

`mix test` includes a comparison with reality: `test/ineffective/runtime_test.exs` runs the examples
in Elixir's documentation under tracing, and checks that every effect which happens was inferred.

Start reading at `Ineffective`, which explains how the parts fit together.
