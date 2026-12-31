defmodule Ineffective.Native do
  @moduledoc """
  The effects of the native code of Erlang.

  Everything written in Elixir or Erlang is inferred, no matter who wrote it, but for the few
  functions in `Ineffective.Assumptions`, which can be turned off. This only leaves functions
  without code: those written in C, in the VM or in libraries it is shipped with. They are the
  instructions all other code is made of, and what they do has to be written down somewhere. This
  is the only place which says so. It must not contain anything that has code; a test ensures
  this. `Ineffective.Primitive` adds how some of these functions pass on their arguments.

  ## Labels

    * `:io` - the console, and access to the group leader, the process which does the input and
      output of others
    * `:fs` - the file system
    * `:net` - the network and other nodes
    * `:os` - the operating system: environment variables, external programs and drivers, halting
      the VM
    * `:process` - starting, linking, monitoring, naming or inspecting processes
    * `:message` - sending and receiving messages, or waiting for them
    * `:state` - mutable state: ETS, the process dictionary, persistent terms, ...
    * `:time` - reading clocks
    * `:random` - randomness and unique references
    * `:code` - loading code, which includes whatever it does while being loaded
    * `:raise`, `:throw`, `:exit` - exceptions raised on purpose. Failures which any expression can
      have, such as a failed match, are not tracked.
    * `:hook` - calls a function found in a message or in mutable state, or a protocol for a value
      found there. What such a function does is an effect of the code which sent or stored it.

  Some effects are not known at compile time. As they may be any other ones, these labels are denied
  wherever something is denied, see `Ineffective.Policy`:

    * `:native` - runs any other native code. It cannot call Elixir functions.
    * `:unavailable` - calls a function whose code is not available. Its module does not exist, like
      one of an optional dependency, or has no debug info.
    * `:dynamic` - calls a function which cannot be determined
  """

  @labels [
    :io,
    :fs,
    :net,
    :os,
    :process,
    :message,
    :state,
    :time,
    :random,
    :code,
    :raise,
    :throw,
    :exit,
    :hook,
    :native,
    :unavailable,
    :dynamic
  ]

  @uncertain [:native, :unavailable, :dynamic]

  # {module, labels, names}. A name covers all arities unless one is given. `:others` are the
  # native functions of a module which are not listed.
  @functions [
    {:erlang, [], :others},
    {:erlang, [:process],
     ~w(alias cancel_timer demonitor exit_signal is_process_alive link monitor
        monitor_node nodes node port_get_data port_set_data ports process_flag process_info
        processes register registered resume_process self spawn spawn_link spawn_opt
        spawn_request_abandon statistics system_flag system_info system_profile unalias unlink
        unregister whereis trace_delivered trace_info seq_trace seq_trace_info seq_trace_print)a},
    {:erlang, [:process], exit: 2, exit: 3},
    {:erlang, [:message], ~w(! send send_after start_timer read_timer hibernate)a},
    {:erlang, [:state], ~w(erase get get_keys put)a},
    {:erlang, [:time],
     ~w(date localtime localtime_to_universaltime monotonic_time now system_time time time_offset
        timestamp universaltime universaltime_to_localtime)a},
    {:erlang, [:random], ~w(unique_integer)a},
    {:erlang, [:os], ~w(halt)a},
    {:erlang, [:io], ~w(display display_string group_leader)a},
    {:erlang, [:net], ~w(dist_ctrl_get_data dist_ctrl_get_data_notification dist_ctrl_get_opt
        dist_ctrl_input_handler dist_ctrl_put_data dist_ctrl_set_opt dist_get_stat setnode)a},
    {:erlang, [:code], ~w(check_old_code delete_module finish_loading function_exported
        has_prepared_code_on_load loaded module_loaded pre_loaded call_on_load_function
        finish_after_on_load)a},
    {:erlang, [:code, :native], ~w(load_nif)a},
    # The body of a function which is replaced by native code.
    {:erlang, [:native], ~w(nif_error)a},
    {:erts_internal, [], :others},
    {:erts_internal, [:process],
     ~w(check_dirty_process_code check_process_code dirty_process_handle_signals
        dist_spawn_request erase_persistent_terms gather_alloc_histograms gather_carrier_info
        group_leader is_process_alive is_process_executing_dirty is_system_process
        no_aux_work_threads notify_breakpoint_hit process_display process_flag processes_next
        purge_module request_system_task scheduler_wall_time spawn_request spawn_system_process
        suspend_process system_check system_monitor trace trace_info trace_pattern
        trace_session_create trace_session_destroy)a},
    {:erts_internal, [:net], ~w(abort_pending_connection create_dist_channel new_connection)a},
    {:erts_internal, [:os],
     ~w(open_port port_call port_close port_command port_connect port_control port_info)a},
    {:erts_internal, [:code], ~w(prepare_loading)a},
    {:erts_internal, [:state],
     ~w(atomics_new counters_add counters_get counters_info counters_new counters_put
        ets_lookup_binary_info ets_raw_first ets_raw_next ets_super_user)a},
    {:erts_literal_area_collector, [:process], :others},
    {:erts_trace_cleaner, [:process], :others},
    {:erl_debugger, [:process], :others},
    {:erl_tracer, [:process, :message], :others},
    {:erts_debug, [], :others},
    {:erts_debug, [:process],
     ~w(breakpoint dirty dirty_cpu dirty_io get_internal_state lcnt_clear lcnt_collect
        lcnt_control set_internal_state)a},
    {:erl_ddll, [:code], :others},
    {:code, [:code], :others},
    {:error_logger, [], :others},
    {:net_kernel, [], :others},
    {:binary, [], :others},
    {:lists, [], :others},
    {:maps, [], :others},
    {:records, [], :others},
    {:math, [], :others},
    {:re, [], :others},
    {:string, [], :others},
    {:unicode, [], :others},
    {:io, [], :others},
    {:file, [], :others},
    {:ets, [:state], :others},
    {:ets, [], ~w(is_compiled_ms match_spec_compile match_spec_run_r)a},
    {:persistent_term, [:state], :others},
    {:atomics, [:state], :others},
    {:os, [:os], :others},
    {:os, [:time], ~w(perf_counter system_time timestamp)a},
    {:prim_eval, [:message], :others},
    {:prim_buffer, [:state], :others},
    {:prim_file, [:fs], :others},
    {:prim_file, [], ~w(internal_name2native internal_native2name internal_normalize_utf8
        is_translatable)a},
    {:prim_net, [:net], :others},
    {:prim_socket, [:net], :others},
    {:prim_tty, [:io], :others},
    {:prim_tty, [], ~w(isprint sizeof_wchar wcswidth wcwidth)a},
    {:zlib, [:state], :others},
    {:zstd, [:state], :others},
    {:asn1rt_nif, [], :others},
    {:crypto, [], :others},
    {:crypto, [:random],
     ~w(dh_generate_key_nif ec_generate_key_nif encapsulate_key_nif evp_generate_key_nif
        pkey_crypt_nif pkey_sign_heavy_nif pkey_sign_nif rand_seed_nif rand_uniform_nif
        rsa_generate_key_nif strong_rand_bytes_nif strong_rand_range_nif)a},
    {:crypto, [:state],
     ~w(enable_fips_mode_nif hash_final_nif hash_final_xof_nif hash_init_nif hash_update_nif
        mac_final_nif mac_init_nif mac_update_nif ng_crypto_final_nif ng_crypto_get_data_nif
        ng_crypto_init_nif ng_crypto_update_nif)a},
    {:crypto, [:code],
     ~w(engine_add_nif engine_by_id_nif engine_ctrl_cmd_strings_nif engine_free_nif
        engine_get_all_methods_nif engine_get_first_nif engine_get_id_nif engine_get_name_nif
        engine_get_next_nif engine_init_nif engine_load_dynamic_nif engine_register_nif
        engine_remove_nif engine_unregister_nif ensure_engine_loaded_nif)a},
    {:dyntrace, [:process], :others},
    {:pubkey_os_cacerts, [:os], :others}
  ]

  # Functions which call another one. If `:spawn`, this happens in another process, and exceptions
  # do not reach the caller.
  @runs %{
    {:erlang, :spawn, 3} => {:spawn, :mfa, 0},
    {:erlang, :spawn_link, 3} => {:spawn, :mfa, 0},
    {:erlang, :spawn_opt, 4} => {:spawn, :mfa, 0},
    {:erlang, :hibernate, 3} => {:call, :mfa, 0},
    {:erts_internal, :spawn_request, 4} => {:spawn, :mfa, 0},
    {:erts_internal, :spawn_system_process, 3} => {:spawn, :mfa, 0},
    {:erts_internal, :dist_spawn_request, 4} => {:spawn, :mfa_tuple, 1}
  }

  @type runs :: {:spawn | :call, :mfa | :mfa_tuple, non_neg_integer}

  @named (for {module, labels, names} when is_list(names) <- @functions, name <- names do
            {{module, name}, labels}
          end)
  @others (for {module, labels, :others} <- @functions do
             {module, labels}
           end)

  # What `:erlang.system_info/1` tells about the VM and never changes while it runs.
  @constants ~w(build_type compat_rel debug_compiled driver_version endian machine nif_version
      os_type os_version otp_release smp_support system_architecture system_version version
      wordsize)a

  @table Map.new(@named)
  @module_table Map.new(@others)

  for {entries, table} <- [{@named, @table}, {@others, @module_table}] do
    if length(entries) != map_size(table),
      do: raise("listed twice: #{inspect(Enum.map(entries, &elem(&1, 0)) -- Map.keys(table))}")
  end

  @doc "All effect labels."
  def labels, do: @labels

  @doc "The labels standing for effects which are not known."
  def uncertain, do: @uncertain

  @doc "The effects of a native function, or `nil` if it is not part of Erlang."
  @spec labels(Ineffective.Core.id()) :: [Ineffective.Effects.label()] | nil
  def labels({module, name, arity}),
    do: @table[{module, {name, arity}}] || @table[{module, name}] || @module_table[module]

  @doc "Whether a call has no effects because of its arguments, although the function has some."
  @spec constant?(Ineffective.Core.id(), [Ineffective.Value.t()]) :: boolean
  def constant?({:erlang, :system_info, 1}, [item]),
    do: Enum.all?(Map.keys(item), &match?({:atom, name} when name in @constants, &1))

  def constant?(_id, _args), do: false

  @doc "The functions which are listed by name."
  @spec names :: [{module, atom | {atom, arity}}]
  def names, do: Map.keys(@table)

  @doc "Which arguments name a function that is called."
  @spec runs(Ineffective.Core.id()) :: runs | nil
  def runs(id), do: @runs[id]
end
