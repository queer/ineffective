defmodule Ineffective.Trusted do
  @moduledoc """
  Effects that are declared here instead of being inferred.

  Everything written in Elixir or Erlang can be inferred. What is left are functions implemented in
  C, and OTP modules whose Erlang code only talks to a server, port or driver. For the latter,
  inference would report `:message` where `:fs` is meant.

  This table is the trusted base of the system: a mistake here makes results wrong, a missing
  function merely gets the effect `:dynamic`.

  ## Labels

    * `:io` - the console, other IO devices and logging
    * `:fs` - the file system
    * `:net` - the network and other nodes
    * `:os` - the operating system: environment variables, external programs, halting the VM
    * `:process` - starting, linking, monitoring, naming or inspecting processes
    * `:message` - sending and receiving messages, or waiting for them
    * `:state` - mutable state: ETS, the process dictionary, application environment, ...
    * `:time` - reading clocks and sleeping
    * `:random` - randomness and unique references
    * `:code` - loading or evaluating code
    * `:telemetry` - running handlers of `:telemetry` events. What they do is not included, as they
      are attached at run time. Neither their results nor failures reach the caller.
    * `:raise`, `:throw`, `:exit` - exceptions raised on purpose. Failures which any expression can
      have, such as a failed match, are not tracked. Neither are errors raised by Elixir and OTP for
      invalid arguments, but functions of these with a name ending in `!` do have the effect.
    * `:dynamic` - unknown: a call target that cannot be determined, or code without debug info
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
    :telemetry,
    :raise,
    :throw,
    :exit,
    :dynamic
  ]

  # {module, labels, names}. A name covers all arities unless one is given.
  # `:all` covers the functions of a module which are not listed elsewhere.
  @functions [
    # Not part of OTP, but there is no other way to tell its handlers apart from unknown code.
    {:telemetry, [:telemetry], ~w(execute execute_lazy)a},
    {:erlang, [], ~w(+ - * / /= =/= == =:= =< < >= > ++ -- abs adler32 adler32_combine and append
        append_element atom_to_binary atom_to_list band binary_part binary_to_atom
        binary_to_existing_atom binary_to_float binary_to_integer binary_to_list binary_to_term
        bit_size bitstring_to_list bnot bor bsl bsr bump_reductions bxor byte_size ceil crc32
        crc32_combine decode_packet delete_element display_string_format div dt_append_vm_tag_data
        dt_get_tag dt_get_tag_data dt_prepend_vm_tag_data dt_put_tag dt_restore_tag dt_spread_tag
        element external_size float float_to_binary float_to_list floor fun_info fun_info_mfa
        fun_to_list get_module_info hd insert_element integer_to_binary integer_to_list
        iolist_size iolist_to_binary iolist_to_iovec is_atom is_binary is_bitstring is_boolean
        is_builtin is_float is_function is_integer is_list is_map is_map_key is_number is_pid
        is_port is_record is_reference is_tuple length list_to_atom list_to_binary
        list_to_bitstring list_to_existing_atom list_to_float list_to_integer list_to_pid
        list_to_port list_to_ref list_to_tuple make_fun make_tuple map_get map_size
        match_spec_test max md5 md5_final md5_init md5_update min not or phash phash2 pid_to_list
        port_to_list posixtime_to_universaltime ref_to_list rem round setelement size
        split_binary subtract term_to_binary term_to_iovec tl trunc tuple_size tuple_to_list
        universaltime_to_posixtime xor garbage_collect)a},
    {:erlang, [:process],
     ~w(alias cancel_timer demonitor exit_signal group_leader is_process_alive link monitor
        monitor_node nodes node port_get_data port_info port_set_data ports process_flag
        process_info processes register registered resume_process self spawn_request_abandon
        suspend_process system_flag system_monitor system_profile statistics unalias
        unlink unregister whereis trace trace_delivered trace_info trace_pattern seq_trace
        seq_trace_info seq_trace_print memory system_info)a},
    {:erlang, [:process], [spawn: 3, spawn_link: 3, spawn_opt: 4]},
    {:erlang, [:message], ~w(! send send_after start_timer read_timer hibernate)a},
    {:erlang, [:state], ~w(erase get get_keys put)a},
    {:erlang, [:time],
     ~w(date localtime localtime_to_universaltime monotonic_time now system_time time time_offset
        timestamp universaltime universaltime_to_localtime)a},
    {:erlang, [:random], ~w(make_ref unique_integer)a},
    {:erlang, [:os],
     ~w(halt open_port port_call port_close port_command port_connect port_control)a},
    {:erlang, [:io], ~w(display display_string)a},
    {:erlang, [:net],
     ~w(disconnect_node dist_ctrl_get_data dist_ctrl_get_data_notification dist_ctrl_get_opt
        dist_ctrl_input_handler dist_ctrl_put_data dist_ctrl_set_opt dist_get_stat setnode)a},
    {:erlang, [:code], ~w(check_old_code delete_module finish_loading function_exported
        has_prepared_code_on_load loaded module_loaded pre_loaded)a},
    {:erlang, [:code, :dynamic], ~w(call_on_load_function finish_after_on_load load_nif)a},
    {:erlang, [:dynamic], ~w(nif_error)a},
    {:erts_internal, [],
     ~w(binary_to_integer cmp_term garbage_collect list_to_integer map_hashmap_children map_next
        map_to_tuple_keys term_to_string term_type time_unit perf_counter_unit get_creation
        get_dflags beamfile_chunk beamfile_module_md5)a},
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
    {:erts_internal, [:process], :all},
    {:erts_literal_area_collector, [:process], :all},
    {:erts_trace_cleaner, [:process], :all},
    {:erl_debugger, [:process], :all},
    {:erts_debug, [], ~w(flat_size same size_shared map_info unaligned_bitstring copy_shared)a},
    {:erts_debug, [:process], :all},
    {:erl_ddll, [:code], :all},
    {:binary, [],
     ~w(at compile_pattern copy decode_unsigned encode_unsigned first last list_to_bin
        longest_common_prefix longest_common_suffix match matches part referenced_byte_size
        split)a},
    {:lists, [], ~w(keyfind keymember keysearch member)a},
    {:maps, [],
     ~w(find from_keys from_list get is_key keys merge put remove take update values to_list
        iterator next)a},
    {:records, [],
     ~w(create get get_definition get_field_names get_module get_name is_exported update)a},
    {:math, [],
     ~w(acos acosh asin asinh atan atan2 atanh ceil cos cosh erf erfc exp floor fmod log log10
        log2 pow sin sinh sqrt tan tanh)a},
    {:re, [], ~w(compile import inspect internal_run run version)a},
    {:string, [], ~w(list_to_float)a},
    {:unicode, [], ~w(bin_is_7bit characters_to_binary characters_to_list)a},
    {:json, [], :all},
    {JSON, [], [decode: 1]},
    {:zlib, [], ~w(compress crc32_combine gunzip gzip uncompress unzip zip)a},
    {:zlib, [:state], :all},
    # With two arguments, these can use a context, which keeps parameters and unfinished data.
    {:zstd, [], [compress: 1, decompress: 1]},
    {:zstd, [], ~w(dict get_dict_id get_frame_header)a},
    {:zstd, [:state], :all},
    {:ets, [], ~w(fun2ms is_compiled_ms match_spec_compile match_spec_run match_spec_run_r)a},
    {:ets, [:state],
     ~w(all delete delete_all_objects delete_object first first_lookup give_away info insert
        insert_new internal_delete_all internal_request_all internal_select_delete last
        last_lookup lookup lookup_element match match_object member new next next_lookup prev
        prev_lookup rename safe_fixtable select select_count select_delete select_replace
        select_reverse setopts slot take update_counter update_element whereis)a},
    {:persistent_term, [:state], :all},
    {:atomics, [:state], :all},
    {:counters, [:state], :all},
    {:application, [:process, :code, :dynamic],
     ~w(ensure_all_started ensure_started restart_application start start_boot stop takeover
        which_applications)a},
    {:application, [:state], :all},
    {:application_controller, [:state], :all},
    {:dets, [:fs, :state], :all},
    {:disk_log, [:fs, :state], :all},
    {:mnesia, [:fs, :net, :state, :dynamic], :all},
    {:rand, [], ~w(uniform_s uniform_real_s normal_s exro928ss_next mwc59)a},
    {:rand, [], [jump: 1, seed_s: 2]},
    {:rand, [:random], :all},
    {:random, [:random], :all},
    {:crypto, [:random],
     ~w(generate_key rand_bytes rand_seed rand_seed_alg rand_seed_alg_s rand_seed_s rand_uniform
        sign strong_rand_bytes strong_rand_range strong_rand_float)a},
    {:crypto, [],
     ~w(hash hash_final hash_final_xof hash_init hash_update hash_equals hash_xof mac macN mac_final
        mac_finalN mac_init mac_update crypto_one_time crypto_one_time_aead crypto_init
        crypto_update crypto_final exor mod_pow verify compute_key bytes_to_integer supports
        hash_info cipher_info pbkdf2_hmac)a},
    # Native code which encodes and decodes binaries.
    {:asn1rt_nif, [], :all},
    {:os, [:time], ~w(perf_counter system_time timestamp)a},
    {:os, [], ~w(type)a},
    {:os, [:os], :all},
    {:init, [:os], :all},
    {:file, [:code, :dynamic, :fs], ~w(consult eval path_eval path_script script)a},
    {:file, [:fs], :all},
    {:file, [], ~w(native_name_encoding format_error)a},
    {:prim_file, [], ~w(internal_name2native internal_native2name internal_normalize_utf8
        is_translatable)a},
    {:prim_file, [:fs], :all},
    {:file_io_server, [:fs], :all},
    {:erl_prim_loader, [:fs], :all},
    {:io, [], ~w(printable_range)a},
    {:io, [:io], :all},
    {:io_lib, [], :all},
    {:user, [:io], :all},
    {Logger, [:io], :all},
    {Logger, [:state], ~w(metadata reset_metadata delete_process_level get_process_level
        put_process_level)a},
    {:logger, [:state], ~w(get_process_metadata set_process_metadata unset_process_metadata
        update_process_metadata)a},
    {:logger, [:io], :all},
    {:error_logger, [:io], :all},
    {:gen_tcp, [:net], :all},
    {:gen_udp, [:net], :all},
    {:gen_sctp, [:net], :all},
    {:inet, [], ~w(ntoa parse_address parse_ipv4_address parse_ipv4strict_address
        parse_ipv6_address parse_ipv6strict_address parse_strict_address)a},
    {:inet, [:net], :all},
    {:inet_res, [:net], :all},
    {:inet_db, [:net], :all},
    {:socket, [:net], :all},
    {:prim_socket, [:net], :all},
    {:prim_inet, [:net], :all},
    {:prim_net, [:net], :all},
    {:net, [:net], :all},
    {:net_adm, [:net], :all},
    {:net_kernel, [:net], :all},
    {:global, [:process, :message, :exit], ~w(send)a},
    {:global, [:process], :all},
    {:pg, [:net, :process], :all},
    {:rpc, [:net, :process, :dynamic], ~w(parallel_eval pmap)a},
    {:rpc, [:net, :process], :all},
    # What the called function raises is passed on, and only known if it is given to `call`.
    {:erpc, [:net, :process, :raise, :exit], ~w(call)a},
    {:erpc, [:net, :process, :raise, :throw, :exit],
     ~w(check_response receive_response wait_response)a},
    {:erpc, [:net, :process], :all},
    {:ssl, [:net], :all},
    {:httpc, [:net], :all},
    {:ftp, [:net], :all},
    {:ssh, [:net], :all},
    {:ssh_sftp, [:net], :all},
    {:code, [:code, :fs], ~w(get_object_code where_is_file)a},
    {:code, [:code], :all},
    {:erl_eval, [:code, :dynamic], :all},
    {:compile, [:code, :dynamic], :all},
    {:elixir, [:code, :dynamic], :all},
    {:elixir_compiler, [:code, :dynamic], :all},
    {:elixir_dispatch, [:code, :dynamic], :all},
    {:elixir_expand, [:code, :dynamic], :all},
    {:elixir_dispatch, [:code], ~w(find_import find_imports)a},
    # Informs compilation tracers, which are part of the compiler.
    {:elixir_env, [:code], ~w(trace)a},
    {:elixir_module, [:state], ~w(compiler_modules data_tables file is_open mode)a},
    {:elixir_module, [:random, :state], ~w(next_counter)a},
    {:elixir_module, [:code, :dynamic], :all},
    {Module.ParallelChecker, [:code, :dynamic], :all},
    {Kernel.ParallelCompiler, [:code, :dynamic], :all},
    {:erl_parse, [], :all},
    {:erl_scan, [], :all},
    {:elixir_tokenizer, [], :all},
    {Code, [],
     ~w(quoted_to_algebra string_to_quoted string_to_quoted_with_comments cursor_context)a},
    {Code, [:raise], ~w(format_string! string_to_quoted! string_to_quoted_with_comments!)a},
    {Code, [:fs, :raise], ~w(format_file!)a},
    {Code, [:code, :dynamic],
     ~w(compile_file compile_quoted compile_string eval_file eval_quoted eval_quoted_with_env
        eval_string load_file require_file)a},
    {Config.Reader, [:code, :dynamic, :fs], ~w(eval! read! read_imports!)a},
    {Macro, [:code, :dynamic],
     ~w(expand expand_literal expand_literals expand_once struct! struct_info!)a},
    # Synchronous requests exit if there is no such process, or no reply in time.
    {:gen, [:process, :message, :exit], ~w(call stop)a},
    {:gen, [:process, :message], :all},
    {:gen_server, [:message, :exit], ~w(call)a},
    {:gen_server, [:process, :message, :exit], ~w(stop)a},
    {:gen_server, [:message], ~w(abcast cast multi_call receive_response reply send_request
        wait_response check_response)a},
    {:gen_server, [:process, :message], :all},
    {:gen_statem, [:message, :exit], ~w(call)a},
    {:gen_statem, [:process, :message, :exit], ~w(stop)a},
    {:gen_statem, [:message], ~w(cast reply send_request receive_response)a},
    {:gen_statem, [:process, :message], :all},
    {:gen_event, [:process, :message, :exit],
     ~w(add_handler add_sup_handler call delete_handler stop
        swap_handler swap_sup_handler sync_notify which_handlers)a},
    {:gen_event, [:process, :message], :all},
    {:supervisor, [], ~w(check_childspecs)a},
    {:supervisor, [:process, :message, :exit],
     ~w(count_children delete_child get_childspec restart_child start_child start_link
        terminate_child which_children)a},
    {:supervisor, [:process, :message, :exit, :dynamic], :all},
    {:proc_lib, [:process, :message, :exit], ~w(stop)a},
    {:proc_lib, [:process], :all},
    {:sys, [:process, :message, :exit],
     ~w(change_code get_state get_status install log log_to_file
        no_debug remove replace_state resume statistics suspend terminate trace)a},
    {:sys, [:process, :message], :all},
    {:timer, [:time], ~w(sleep)a},
    {:timer, [], ~w(hms hours minutes now_diff seconds)a},
    {:timer, [:time, :message], ~w(apply_after apply_interval apply_repeatedly cancel exit_after
        kill_after send_after send_interval start)a},
    {:dbg, [:process, :io], :all},
    {:trace, [:process], :all},
    # Exception modules are rarely known statically where an exception is handled, and values are
    # mostly inspected to build error messages. User code called for this is assumed to be pure.
    {Exception, [],
     ~w(blame blame_mfa exception? format format_banner format_exit format_stacktrace message
        normalize)a},
    {Inspect, [], ~w(inspect)a},
    {Inspect.Algebra, [], ~w(to_doc to_doc_with_opts)a},
    {Inspect.Opts, [], ~w(default_inspect_fun)a},
    # Which strings are valid identifiers depends on how Elixir was built.
    {Macro, [], ~w(classify_atom inspect_atom)a},
    {Macro, [], [to_string: 1]},
    # Describes strings that are no valid Unicode, whose content could be anything.
    {UnicodeConversionError, [], ~w(exception)a},
    # Streams of files and devices have effects when used, which may be where nothing is known
    # about them anymore. They are thus counted where a stream is created. See
    # `@eager_streams`.
    {File, [:fs, :raise], ~w(stream!)a},
    {IO, [:io], ~w(binstream stream warn)a},
    {Kernel, [], ~w(inspect)a},
    # The functions called by these arrive as a message, or as an argument of `init/1`.
    {Agent, [:process, :message], ~w(start start_link)a},
    {Agent, [:process, :message, :exit], ~w(get get_and_update update)a},
    {Agent, [:message], ~w(cast)a},
    {GenServer, [:message], ~w(abcast cast)a},
    {Task, [:process, :message], ~w(async)a},
    {Task.Supervised, [:process, :message], :all},
    {Task.Supervisor, [:process, :message, :exit], ~w(async async_nolink start_child)a},
    {DynamicSupervisor, [:process, :message, :exit], ~w(start_child)a},
    {Supervisor, [:process, :message, :exit], ~w(start_child)a},
    # The default ports are configuration, which is set by the application starting Elixir.
    {URI, [], [default_port: 1]},
    # Reads a field written as `map.field()`, and warns that this is deprecated.
    {:elixir_erl_pass, [], ~w(parens_map_field)a},
    {Process, [:time], ~w(sleep)a}
  ]

  # Modules, or some of their functions, which call functions they are given.
  @calls_arguments [:dets, :disk_log, :erpc, :httpc, :json, :logger, :rpc, :ssl, Logger] ++
                     [{:global, :trans}, {:global, :register_name}, {:global, :re_register_name}] ++
                     [{:global, :register_name_external}, {Code, :string_to_quoted}] ++
                     [{Code, :string_to_quoted!}, {Code, :string_to_quoted_with_comments}] ++
                     [{Code, :string_to_quoted_with_comments!}]

  # Modules which send functions they are given to other processes, which call them. A server may
  # not do so, but `Agent` and others are based on this. If it does, the sender decides what is run.
  @sends_arguments [:gen, :gen_event, :gen_server, :gen_statem, :sys, Agent, GenServer, Task] ++
                     [Task.Supervised, Task.Supervisor]

  # Streams whose effects are counted where they are created.
  @eager_streams [File.Stream, GenEvent.Stream, IO.Stream]

  # Functions whose standard implementations all do the same with their arguments. If the type of a
  # value is unknown, one of them stands for all, which saves a lot of time.
  @representatives %{
    {Enumerable, :reduce} => Enumerable.List,
    {JSON.Encoder, :encode} => JSON.Encoder.List,
    {List.Chars, :to_charlist} => List.Chars.List,
    {String.Chars, :to_string} => String.Chars.BitString
  }

  # Atoms which are no modules, but often occur where one is optional. The last ones are removed
  # modules which `Enum` still supports as an argument.
  # `Plug.MissingAdapter` stands for a connection that does not exist.
  @not_modules [
    nil,
    :undefined,
    true,
    false,
    :asc,
    :desc,
    :Dict,
    :HashDict,
    :HashSet,
    Plug.MissingAdapter
  ]

  # Effects a module or function only uses internally, which cannot be observed from the outside.
  # `Enum.max/2` and others use a unique reference to recognize the first element. `maps` marks
  # its own errors with a unique reference, to turn them into ordinary argument errors.
  # `Regex` checks which version of OTP a pattern was compiled for, and what this one supports.
  @encapsulated %{
    Regex => [:code, :process],
    :maps => [:random, :raise],
    {Enum, :aggregate} => [:random]
  }

  # Modules calling functions of modules found in data: calendars, implementations of `Access`,
  # exceptions passed to `raise/1`, and registries in `{:via, module, name}`. If these are unknown,
  # their functions are assumed to be pure, as dates, `data[key]`, `raise error` and
  # `GenServer.call(server, request)` are used everywhere.
  @assumes_pure_callbacks [
                            Access,
                            Kernel.Utils,
                            Calendar,
                            Date,
                            Date.Range,
                            DateTime,
                            GenServer,
                            NaiveDateTime,
                            Time
                          ] ++
                            [Enumerable.Date.Range, String.Chars.Date, String.Chars.DateTime] ++
                            [String.Chars.NaiveDateTime, String.Chars.Time]

  # Functions running code given by name or as a function, starting at the given argument. If
  # `:spawn`, this happens in another process, and exceptions do not reach the caller.
  @runs %{
    {:erlang, :spawn, 3} => {:spawn, :mfa, 0},
    {:erlang, :spawn_link, 3} => {:spawn, :mfa, 0},
    {:erlang, :spawn_opt, 4} => {:spawn, :mfa, 0},
    {:erlang, :hibernate, 3} => {:call, :mfa, 0},
    {:erts_internal, :spawn_request, 4} => {:spawn, :mfa, 0},
    {:erts_internal, :spawn_system_process, 3} => {:spawn, :mfa, 0},
    {:erts_internal, :dist_spawn_request, 4} => {:spawn, :mfa_tuple, 1},
    {:proc_lib, :spawn, 1} => {:spawn, :fun, 0},
    {:telemetry, :execute_lazy, 2} => {:call, :fun, 1},
    {:telemetry, :execute_lazy, 3} => {:call, :fun, 2},
    {:proc_lib, :spawn, 2} => {:spawn, :fun, 1},
    {:proc_lib, :spawn, 3} => {:spawn, :mfa, 0},
    {:proc_lib, :spawn, 4} => {:spawn, :mfa, 1},
    {:proc_lib, :spawn_link, 1} => {:spawn, :fun, 0},
    {:proc_lib, :spawn_link, 2} => {:spawn, :fun, 1},
    {:proc_lib, :spawn_link, 3} => {:spawn, :mfa, 0},
    {:proc_lib, :spawn_link, 4} => {:spawn, :mfa, 1},
    {:proc_lib, :spawn_opt, 2} => {:spawn, :fun, 0},
    {:proc_lib, :spawn_opt, 3} => {:spawn, :fun, 1},
    {:proc_lib, :spawn_opt, 4} => {:spawn, :mfa, 0},
    {:proc_lib, :spawn_opt, 5} => {:spawn, :mfa, 1},
    {:proc_lib, :start, 3} => {:spawn, :mfa, 0},
    {:proc_lib, :start, 4} => {:spawn, :mfa, 0},
    {:proc_lib, :start, 5} => {:spawn, :mfa, 0},
    {:proc_lib, :start_link, 3} => {:spawn, :mfa, 0},
    {:proc_lib, :start_link, 4} => {:spawn, :mfa, 0},
    {:proc_lib, :start_link, 5} => {:spawn, :mfa, 0},
    {:proc_lib, :start_monitor, 3} => {:spawn, :mfa, 0},
    {:proc_lib, :start_monitor, 4} => {:spawn, :mfa, 0},
    {:proc_lib, :start_monitor, 5} => {:spawn, :mfa, 0},
    {:proc_lib, :hibernate, 3} => {:call, :mfa, 0},
    {:timer, :apply_after, 2} => {:spawn, :fun, 1},
    {:timer, :apply_after, 3} => {:spawn, :fun, 1},
    {:timer, :apply_after, 4} => {:spawn, :mfa, 1},
    {:timer, :apply_interval, 2} => {:spawn, :fun, 1},
    {:timer, :apply_interval, 3} => {:spawn, :fun, 1},
    {:timer, :apply_interval, 4} => {:spawn, :mfa, 1},
    {:timer, :apply_repeatedly, 2} => {:spawn, :fun, 1},
    {:timer, :apply_repeatedly, 3} => {:spawn, :fun, 1},
    {:timer, :apply_repeatedly, 4} => {:spawn, :mfa, 1},
    {:erpc, :call, 2} => {:call, :fun, 1},
    {:erpc, :call, 3} => {:call, :fun, 1},
    {:erpc, :call, 4} => {:call, :mfa, 1},
    {:erpc, :call, 5} => {:call, :mfa, 1},
    {:erpc, :cast, 2} => {:spawn, :fun, 1},
    {:erpc, :cast, 4} => {:spawn, :mfa, 1},
    {:erpc, :multicall, 2} => {:spawn, :fun, 1},
    {:erpc, :multicall, 3} => {:spawn, :fun, 1},
    {:erpc, :multicall, 4} => {:spawn, :mfa, 1},
    {:erpc, :multicall, 5} => {:spawn, :mfa, 1},
    {:erpc, :multicast, 2} => {:spawn, :fun, 1},
    {:erpc, :multicast, 4} => {:spawn, :mfa, 1},
    {:erpc, :send_request, 2} => {:spawn, :fun, 1},
    {:erpc, :send_request, 4} => {:spawn, :mfa, 1},
    {:io_lib, :print, 2} => {:call, :fun, 1},
    {:net, :call, 4} => {:spawn, :mfa, 1},
    {:net, :cast, 4} => {:spawn, :mfa, 1},
    {:rpc, :async_call, 4} => {:spawn, :mfa, 1},
    {:rpc, :block_call, 4} => {:spawn, :mfa, 1},
    {:rpc, :block_call, 5} => {:spawn, :mfa, 1},
    {:rpc, :call, 4} => {:spawn, :mfa, 1},
    {:rpc, :call, 5} => {:spawn, :mfa, 1},
    {:rpc, :cast, 4} => {:spawn, :mfa, 1},
    {:rpc, :multicall, 3} => {:spawn, :mfa, 0},
    # Also accepts a timeout as last argument instead of nodes as first one.
    {:rpc, :multicall, 4} => {:spawn, :mfa, 1},
    {:rpc, :multicall, 5} => {:spawn, :mfa, 1},
    {:gen_server, :start, 3} => {:spawn, {:callbacks, :gen_server}, 0},
    {:gen_server, :start, 4} => {:spawn, {:callbacks, :gen_server}, 1},
    {:gen_server, :start_link, 3} => {:spawn, {:callbacks, :gen_server}, 0},
    {:gen_server, :start_link, 4} => {:spawn, {:callbacks, :gen_server}, 1},
    {:gen_server, :start_monitor, 3} => {:spawn, {:callbacks, :gen_server}, 0},
    {:gen_server, :start_monitor, 4} => {:spawn, {:callbacks, :gen_server}, 1},
    {:gen_server, :enter_loop, 3} => {:call, {:callbacks, :gen_server}, 0},
    {:gen_server, :enter_loop, 4} => {:call, {:callbacks, :gen_server}, 0},
    {:gen_server, :enter_loop, 5} => {:call, {:callbacks, :gen_server}, 0},
    {:gen_statem, :start, 3} => {:spawn, {:callbacks, :gen_statem}, 0},
    {:gen_statem, :start, 4} => {:spawn, {:callbacks, :gen_statem}, 1},
    {:gen_statem, :start_link, 3} => {:spawn, {:callbacks, :gen_statem}, 0},
    {:gen_statem, :start_link, 4} => {:spawn, {:callbacks, :gen_statem}, 1},
    {:gen_statem, :start_monitor, 3} => {:spawn, {:callbacks, :gen_statem}, 0},
    {:gen_statem, :start_monitor, 4} => {:spawn, {:callbacks, :gen_statem}, 1},
    {:supervisor, :start_link, 2} => {:spawn, :supervisor, 0},
    {:supervisor, :start_link, 3} => {:spawn, :supervisor, 1},
    {:supervisor, :start_child, 2} => {:spawn, :child, 1},
    {DynamicSupervisor, :start_child, 2} => {:spawn, :any_child, 1},
    {Supervisor, :start_child, 2} => {:spawn, :any_child, 1},
    {:gen, :start, 5} => {:spawn, {:callbacks, :gen}, 2},
    {:gen, :start, 6} => {:spawn, {:callbacks, :gen}, 3},
    {Agent, :start, 3} => {:spawn, :mfa, 0},
    {Agent, :start, 4} => {:spawn, :mfa, 0},
    {Agent, :start_link, 3} => {:spawn, :mfa, 0},
    {Agent, :start_link, 4} => {:spawn, :mfa, 0},
    {Agent, :cast, 4} => {:spawn, :prefixed_mfa, 1},
    {Agent, :get, 4} => {:spawn, :prefixed_mfa, 1},
    {Agent, :get, 5} => {:spawn, :prefixed_mfa, 1},
    {Agent, :get_and_update, 4} => {:spawn, :prefixed_mfa, 1},
    {Agent, :get_and_update, 5} => {:spawn, :prefixed_mfa, 1},
    {Agent, :update, 4} => {:spawn, :prefixed_mfa, 1},
    {Agent, :update, 5} => {:spawn, :prefixed_mfa, 1},
    {Task, :async, 1} => {:spawn, :fun, 0},
    {Task, :async, 3} => {:spawn, :mfa, 0},
    {Task.Supervised, :start, 3} => {:spawn, :mfa_tuple, 2},
    {Task.Supervised, :start_link, 3} => {:spawn, :mfa_tuple, 2},
    {Task.Supervised, :stream, 7} => {:spawn, :prefixed_mfa_tuple, 4},
    {Task.Supervisor, :async, 4} => {:spawn, :mfa, 1},
    {Task.Supervisor, :async, 5} => {:spawn, :mfa, 1},
    {Task.Supervisor, :async_nolink, 4} => {:spawn, :mfa, 1},
    {Task.Supervisor, :async_nolink, 5} => {:spawn, :mfa, 1},
    {Task.Supervisor, :start_child, 4} => {:spawn, :mfa, 1},
    {Task.Supervisor, :start_child, 5} => {:spawn, :mfa, 1},
    {:gen_event, :add_handler, 3} => {:spawn, {:callbacks, :gen_event}, 1},
    {:gen_event, :add_sup_handler, 3} => {:spawn, {:callbacks, :gen_event}, 1}
  }

  @type entry :: %{
          labels: [Ineffective.Effects.label()],
          calls_arguments: nil | :spawn | :call,
          runs: nil | {:spawn | :call, term, non_neg_integer}
        }

  @named (for {module, labels, names} when is_list(names) <- @functions, name <- names do
            {{module, name}, labels}
          end)
  @modules (for {module, labels, :all} <- @functions do
              {module, labels}
            end)

  @table Map.new(@named)
  @module_table Map.new(@modules)

  for {what, entries, table} <- [
        {"function", @named, @table},
        {"module", @modules, @module_table}
      ] do
    if length(entries) != map_size(table) do
      keys = Enum.map(entries, &elem(&1, 0))
      raise "#{what} listed twice: #{inspect(keys -- Map.keys(table))}"
    end
  end

  @doc "All effect labels."
  def labels, do: @labels

  @doc "Whether a protocol is implemented by collections."
  def collection?(protocol), do: protocol in [Enumerable, Collectable]

  @doc "Streams which do not have effects of their own when they are used."
  def eager_streams, do: @eager_streams

  @doc "The standard implementation that stands for all others if the type of a value is unknown."
  def representative(protocol, name), do: @representatives[{protocol, name}]

  @doc "Whether an atom is known not to be the name of a module."
  def not_module?(atom), do: atom in @not_modules

  @doc "Labels to remove from the inferred effects of a function."
  def encapsulated(module, name),
    do: Map.get(@encapsulated, module) || Map.get(@encapsulated, {module, name}, [])

  @doc "The declared effects of a function, if there are any."
  @spec get(Ineffective.Core.id()) :: entry | nil
  # exit/1 raises an exception and exit/2 sends a signal. See `Ineffective.Primitive` for exit/1.
  def get({:erlang, :exit, arity}) when arity > 1, do: entry([:process], {:erlang, :exit}, nil)

  def get({module, name, arity} = id) do
    labels =
      @table[{module, {name, arity}}] || @table[{module, name}] || @module_table[module]

    if labels, do: entry(labels, {module, name}, @runs[id])
  end

  @doc "Whether unknown modules called by the given one are assumed to be pure."
  def assumes_pure_callbacks?(module), do: module in @assumes_pure_callbacks

  @doc "Whether the standard library calls this function to warn about deprecated usage."
  def deprecation_warning?(module, name), do: module == IO and name in [:warn, :warn_once]

  defp entry(labels, {module, _name} = function, runs) do
    calls_arguments =
      cond do
        module in @calls_arguments or function in @calls_arguments -> :call
        module in @sends_arguments -> :spawn
        true -> nil
      end

    %{labels: labels, calls_arguments: calls_arguments, runs: runs}
  end
end
