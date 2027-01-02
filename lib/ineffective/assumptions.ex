defmodule Ineffective.Assumptions do
  @assumptions [
    {"turn a value into text for people. They call any implementation of `Inspect` or any " <>
       "`c:Exception.message/1`, and even look for source code. If one of these has effects, " <>
       "they are missed.",
     [
       {"Kernel.inspect/2", []},
       {"Exception.message/1", []},
       {"Macro.to_string/1", []},
       {"Macro.classify_atom/1", []},
       {"Macro.inspect_atom/2", []},
       {"Macro.inspect_atom/3", []}
     ]},
    {"print a warning. Many functions of Elixir do so for deprecated arguments, even " <>
       "`Enum.at/2` and `Map.take/2`. **Warnings printed by your own code are missed as well**, " <>
       "unless you assume `[:io]` for these.",
     [
       {"IO.warn/1", []},
       {"IO.warn/2", []},
       {"IO.warn_once/3", []}
     ]},
    {"write to the log, as `Logger` does. Handlers, filters and formatters are part of the " <>
       "configuration and could do anything else. The effects of a function given to `Logger` " <>
       "are found, but not those of one given to `:logger`.", [{":logger", [:io]}]},
    {"ask a process to access files, so that only `:message` and the like would be left of them.",
     [{":file", [:fs]}]},
    {"are part of the same module, but only ask for a setting of the VM.",
     [{":file.native_name_encoding/0", []}]},
    {"evaluate the content of a file, as the exception to the above.",
     [
       {":file.eval/1", [:fs, :dynamic]},
       {":file.eval/2", [:fs, :dynamic]},
       {":file.path_eval/2", [:fs, :dynamic]},
       {":file.path_eval/3", [:fs, :dynamic]},
       {":file.script/1", [:fs, :dynamic]},
       {":file.script/2", [:fs, :dynamic]},
       {":file.path_script/2", [:fs, :dynamic]},
       {":file.path_script/3", [:fs, :dynamic]}
     ]},
    {"evaluate or compile code which is given as data, and may do anything. Error messages and " <>
       "configuration files lead there from almost everywhere. Inferring what the interpreter and " <>
       "the compiler do by themselves takes most of the time, and adds nothing to `:dynamic` for " <>
       "a rule which denies it. Other effects are not listed.",
     [
       {":erl_eval.expr/2", [:dynamic]},
       {":erl_eval.expr/3", [:dynamic]},
       {":erl_eval.expr/4", [:dynamic]},
       {":erl_eval.expr/5", [:dynamic]},
       {":erl_eval.exprs/2", [:dynamic]},
       {":erl_eval.exprs/3", [:dynamic]},
       {":erl_eval.exprs/4", [:dynamic]},
       {":erl_eval.expr_list/2", [:dynamic]},
       {":erl_eval.expr_list/3", [:dynamic]},
       {":erl_eval.expr_list/4", [:dynamic]},
       {":erl_eval.match_clause/4", [:dynamic]},
       {":compile.forms/1", [:dynamic]},
       {":compile.forms/2", [:dynamic]},
       {":compile.noenv_forms/2", [:dynamic]},
       {":compile.file/1", [:fs, :dynamic]},
       {":compile.file/2", [:fs, :dynamic]},
       {":compile.noenv_file/2", [:fs, :dynamic]},
       # Turns the debug info of a module written in Elixir into Erlang.
       {":elixir_erl.debug_info/4", [:dynamic]},
       # The same for code, such as what a macro returns.
       {":elixir_erl_pass.translate/3", [:dynamic]},
       {"Code.eval_string/3", [:dynamic]},
       {"Code.eval_quoted/3", [:dynamic]},
       {"Code.eval_quoted_with_env/4", [:dynamic]},
       {"Code.eval_file/2", [:fs, :dynamic]},
       {"Code.compile_string/2", [:dynamic]},
       {"Code.compile_quoted/2", [:dynamic]},
       {"Code.compile_file/2", [:fs, :dynamic]},
       {"Code.require_file/2", [:fs, :dynamic]},
       {":elixir.eval_forms/3", [:dynamic]},
       {":elixir.eval_forms/4", [:dynamic]},
       {":elixir.eval_quoted/3", [:dynamic]},
       {":elixir.eval_quoted/4", [:dynamic]},
       {":elixir_compiler.string/3", [:dynamic]},
       {":elixir_compiler.quoted/3", [:dynamic]},
       {":elixir_compiler.file/2", [:fs, :dynamic]},
       {":elixir_module.compile/6", [:dynamic]}
     ]},
    {"allow to debug every `GenServer` and the like. Files it is told to write a log to, " <>
       "functions for debugging, which can be installed in a running process, and " <>
       "`c:GenServer.code_change/3` are missed.",
     [
       {":sys.debug_options/1", []},
       {":sys.handle_debug/4", []},
       {":sys.handle_system_msg/6", [:exit, :message, :process]},
       {":sys.handle_system_msg/7", [:exit, :message, :process]}
     ]},
    {"do not exist, but deprecated parts of Elixir still mention them.",
     [{":HashDict", []}, {":HashSet", []}]}
  ]

  @moduledoc """
  What is assumed about some functions of Elixir and Erlang by default.

  Effects are inferred from code, no matter whose it is. A few functions can do almost anything in
  theory, and are used almost everywhere. Without assumptions about them, results are correct but of
  little use: `File.write!/2` has nearly all effects, and so has whatever raises an exception with
  `inspect/1` in its message.

  These assumptions are the only knowledge about functions which have code. Nothing else depends on
  them, and all of them can be changed.

  ## What is assumed

  An assumption is `{pattern, effects}`. It describes what a call does:

    * Callers have these effects, and nothing is inferred from the code of the function, or of
      what it calls.
    * Functions it is given count as called, as nobody knows what it does with them. This may
      happen in another process, unless the function is declared with `:handles_in_process`. A
      function can also be given as `{module, name, args}`, which is `:dynamic` if either the module
      or the name is not known.
    * What it returns is only known from its typespec. Calling a function found there is a `:hook`.

  With `{pattern, effects, leaf: true}`, it calls nothing that it is given, and returns no functions
  but those. This gives better results for functions which only work with data. **If it is wrong,
  the effects of callbacks are missed**, and nothing warns about that. A new version of a library
  can make it wrong.

  Assumptions say nothing about the function itself. When it belongs to the checked project, rules
  still apply to what its code does, so assuming no effects for a function does not hide that it
  has some. Its callers are only checked for the assumed ones. Reports tell where an effect was
  assumed.

  ## Changing the defaults

  An entry in `:assume` replaces the default for the same function. An entry for a module replaces
  all defaults for functions of this module:

      ineffective: [
        assume: [{"IO.warn/1", [:io]}, {"IO.warn/2", [:io]}],
        ...
      ]

  To infer everything, turn the defaults off. Those which are still wanted can be listed in
  `:assume`.

      ineffective: [
        default_assumptions: false,
        ...
      ]

  ## Defaults

  All of these are leaves. What they are given often contains functions, which they only call in the
  cases listed here.

  #{for {reason, assumptions} <- @assumptions do
    names = Enum.map_join(assumptions, "\n", fn {source, effects} -> "      * `#{source}` - `#{inspect(effects)}`" end)
    "  * Functions which #{reason}\n\n#{names}\n\n"
  end}
  """

  @doc "All default assumptions, in the format of the option `:assume`."
  @spec default() :: [{String.t(), [atom], keyword}]
  def default do
    for {_reason, assumptions} <- @assumptions,
        {source, effects} <- assumptions,
        do: {source, effects, leaf: true}
  end
end
