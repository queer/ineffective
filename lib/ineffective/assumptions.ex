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

  ## Changing them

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

  ## Assumptions

  As with `:assume`, the functions are also assumed not to call functions they are given.

  #{for {reason, assumptions} <- @assumptions do
    names = Enum.map_join(assumptions, "\n", fn {source, effects} -> "      * `#{source}` - `#{inspect(effects)}`" end)
    "  * Functions which #{reason}\n\n#{names}\n\n"
  end}
  """

  @doc "All assumptions, in the format of the option `:assume`."
  @spec default() :: [{String.t(), [atom]}]
  def default, do: Enum.flat_map(@assumptions, &elem(&1, 1))
end
