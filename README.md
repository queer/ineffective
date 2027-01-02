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

It needs Elixir 1.20 or later, with Erlang/OTP 27, 28 or 29. See [Limits](#limits) for what results
rely on and what is not found.

To see effects without a policy:

```
$ mix ineffective Enum.map/2
Enum.map/2
  effects: :raise
  and those of:
    - Enumerable.reduce for argument 1
    - calling argument 2

$ mix ineffective --explain "Shop.*"
```

## Effects

| Effect | Meaning |
| --- | --- |
| `:io` | console, group leader |
| `:fs` | file system |
| `:net` | network, other nodes |
| `:os` | environment variables, external programs, halting the VM |
| `:process` | starting, linking, monitoring, naming or inspecting processes |
| `:message` | sending, receiving or waiting for messages |
| `:state` | ETS, process dictionary, persistent terms, ... |
| `:time` | clocks |
| `:random` | randomness, unique references |
| `:code` | loading code |
| `:raise`, `:throw`, `:exit` | exceptions raised on purpose and not caught |
| `:hook` | calls a function found in a message or in mutable state, which is an effect of whoever sent or stored it |
| `:native` | runs native code which is not part of Erlang |
| `:unavailable` | calls code which is not there, such as an optional dependency, or has no debug info |
| `:dynamic` | calls a function which cannot be determined |

The last three stand for effects which are not known. They are denied wherever any effect is denied,
unless a rule lists them. A rule for `:dynamic` also covers the other two.

Rules match a module, a namespace (`"Shop.*"`), a function (`"Shop.Clock.now/0"`) or everything
(`"*"`). The most specific rule that mentions an effect decides. See `Ineffective.Policy`.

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

@handles_in_process :in_transaction
def transaction(fun), do: Shop.Repo.transaction(fun)
```

A transaction belongs to the process which opened it, so a process started by `fun` still has the
effect, unless it opens its own. `@handles` is for effects which are taken care of in any process.

`use Ineffective` is only needed in modules which declare something. It leaves nothing to run, but
the library has to be there in every environment the project is compiled in. See
`Ineffective.Declaration` for details.

## Rules for callbacks

A function given to another one may have to be more careful than the code around it. This denies
charging a customer while a transaction is open, but not before or after that:

```elixir
rules: [
  {"Shop.Repo.transaction/1", callbacks: [deny: [:billing]]}
]
```

It applies wherever the project calls this function, also if the callback was passed through others.
Each number of arguments needs a rule of its own: `transaction/2` is another function.

This is about what runs inside of a callback, not about order. That something happens only once, or
only after something else has succeeded, cannot be checked.

## What is followed

Only native functions are listed in a table, `Ineffective.Native`: they have no code to look at, and
everything else is made of them. All other effects are inferred from code. Nothing is known in
advance about any library, including Elixir and OTP, but for the assumptions below. A `GenServer` is
code that spawns, sends and receives.

- Calls through any number of functions, modules, dependencies, Elixir and OTP.
- Functions passed as arguments, captured, returned, or stored in data. `Enum.map/2` has the effects
  of the function it is given, separately for every caller.
- Modules in variables, arguments, attributes and structs, `apply/3`, and `apply(Known, name, args)`
  with an unknown name.
- Calls to a module which is not known, as in `module.run(x)`: it can be any module of the project
  and its runtime dependencies which has such a function.
- Functions and modules given to a process when it is started or sent a message. The callbacks of a
  `GenServer` count where it is started.
- Protocols: the implementation for a known type, otherwise all that could be meant.
- `try`, `catch`, `rescue`: a caught exception is no effect. `rescue KeyError` only catches what is
  known to be a `KeyError`.
- Patterns and guards, as far as the values they test are known.

An effect that depends on an argument of a public function is part of its signature, but no
violation. It counts where the function is called with an argument that has the effect.

## Assumptions

A few functions of Elixir and Erlang can do almost anything in theory and are used almost everywhere.
`inspect/2` runs any implementation of `Inspect`, and writing to a log runs any handler. Inferring
this is correct, but of little use: `File.write!/2` would have nearly all effects. So these functions
have assumed effects by default, which are used instead of inferring them:

| Functions | Effects | What is missed |
| --- | --- | --- |
| `inspect/2`, `Exception.message/1`, `Macro.to_string/1`, and what these use for atoms | none | effects of implementations of `Inspect` and `message/1` |
| `IO.warn/1`, `IO.warn/2` | none | **warnings your own code prints** |
| `:logger`, which `Logger` uses | `:io` | effects of handlers, filters and formatters |
| `:file`, which `File` uses | `:fs` | messages to the process which does the work |
| debugging support in every `GenServer` | `:message`, `:process`, `:exit` | debug functions and logs, `code_change/3` |
| `Code.eval_string/3`, `Code.compile_file/2`, `:erl_eval`, `:compile`, and the like | `:dynamic`, and `:fs` for files | effects of the interpreter and the compiler |
| `:HashDict`, `:HashSet` | none | nothing: these do not exist, but are still mentioned in Elixir |

`Ineffective.Assumptions` has the complete list and the reasons. It is the only place which knows
anything about functions that have code.

Entries in `assume` replace defaults and add assumptions of your own, for functions or modules:

```elixir
ineffective: [
  rules: [...],
  assume: [
    # Report warnings, also those of Elixir about deprecated arguments.
    {"IO.warn/1", [:io]},
    {"IO.warn/2", [:io]},
    # A library which decides at run time what to call.
    {"Shop.Repo", [:net, :raise]},
    # A function which works with data and calls nothing it is given.
    {"Shop.Native.hash/1", [], leaf: true}
  ]
]
```

Functions given to an assumed one count as called, so `Shop.Repo.transaction(fun)` still has the
effects of `fun`. So do those given as `{module, name, args}`. With `leaf: true` they are ignored, as they are for the defaults. **If that is
wrong, their effects are missed**, and a new version of a library can make it wrong.

An assumption is about calls. If the function belongs to the project, its own code is still checked.

To infer everything, turn the defaults off. Expect many more effects, above all `:dynamic`:

```elixir
ineffective: [
  default_assumptions: false,
  rules: [...]
]
```

## Limits

A result is wrong if one of these does not hold:

- The table of native functions is right, and so are typespecs. These are only used where nothing else
  is known about a value, such as the result of a native function or a part of a message.
- All code is there when checking. A module or an implementation of a protocol which is added later
  may do anything.
- Declarations and assumptions are right: a function has the effects declared for it, and takes care
  of those it `@handles`. One with `@handles_in_process` calls what it is given in the same process.
- A map with a key `__struct__` is a struct.
- `x.y` reads a field unless `x` is known to be a module. Calling a function like this, without
  parentheses, is deprecated.

Messages, state and exceptions separate those who write from those who read:

- Sending or storing a function has the effects of that function, as somebody may call it. Calling a
  function found that way is only a `:hook`.
- The same holds for exceptions. Throwing a function, or exiting with one, has its effects. So does
  raising one, unless it comes from a parameter. Calling what was caught has its effects if the
  exception is raised in the same `try`, and is a `:hook` in any case.
- What a process does in response to a message is not attributed to the sender. `GenServer.call/2`
  only has the effects of talking to a process, such as `:message`.
- A function can also be given as `{module, name, args}`, or as three values in a row, like supervisors
  and tasks do. It counts like `&Mod.fun/1` if the module and the name can be found. If one of them
  is not known, it is `:dynamic` when it is given to a function with assumed effects. When it is sent or
  stored, it is `:dynamic` if there is a function which fits the other part and the number of
  arguments. Without such a function, or if that number is not known, only the code that calls it later
  is `:dynamic`, as most data like this is no function. An empty list only counts in a tuple, and if
  neither the module nor the name comes from a parameter.
- The same goes for a module next to a name without arguments, such as `{module, name}`,
  `{module, name, arity}` or `{module, {name, args}}`, and for a map or keywords with both, such as
  `%{module: Mod, function: :fun}`. Here, both have to be known there or by a caller.
- If the structure of a value is too large to keep, all that is known is what can be reached through it.
  A function found there is called with unknown arguments. If it calls a module that is one of them,
  as in `fn module -> module.run() end`, this is `:dynamic` if more than a few could be meant.
- Whoever calls a function that was sent as `{module, name, args}` is `:dynamic`. This includes
  starting a supervisor, a task or an agent.
- Data which looks like `{module, name, args}` counts as such a function by mistake. In data with
  very many of these, such as syntax trees, only some are looked at.

Also:

- In large groups of functions which call each other, details are lost to get done in time, and a
  function may have effects it cannot have. This is rare: keeping them for twice as many steps
  removed none in 840 functions of four libraries. Which ones is the same every time, but may change
  with the code around it. A check that reuses earlier results can differ in this from one that
  starts anew.
- Effects are a set. Their order, how often they happen and under which condition is not known.
- Failures any expression can have are not tracked, such as a failed match. Those raised by code are,
  so many functions of the standard library have the effect `:raise`.
- Macros are not checked, but the code they generate is.
- Modules compiled without debug info are `:unavailable`. Mix includes it by default.

## Cost

Only functions with a rule that denies something are analysed, together with all they call.

How long this takes the first time depends on what is reached: from a second for plain data
structures to several minutes for everything which starts processes or sockets. Assumptions about
functions many others depend on are the best way to reduce it.

The Mix tasks only consider the applications of your project. If you call `Ineffective.infer/2` or
`Ineffective.check/3` yourself, give them `:applications`. Otherwise, a dynamic call may be one to
any module in the code path, including Mix, ExUnit and all of OTP.

Results are kept in `_build`. After a change to the project, only the changed functions and what
depends on them are analysed again, which mostly takes seconds. There are exceptions:

- A change to a dependency, Elixir, OTP or the configuration discards all results.
- A change to types, specifications or declared effects discards all that depend on the project.
- Some functions can be reached from Elixir or OTP through dynamic calls, such as callbacks and
  implementations of protocols. Changing what these use can take almost as long as the first time.

## Development

`mix test` includes a comparison with reality: `test/ineffective/runtime_test.exs` runs the examples
in Elixir's documentation under tracing, and checks that every effect which happens was inferred.

Start reading at `Ineffective`, which explains how the parts fit together.
