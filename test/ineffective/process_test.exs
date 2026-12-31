defmodule Ineffective.ProcessTest do
  use Ineffective.EffectCase, async: false

  # A transaction belongs to the process which opened it.
  @repo """
  defmodule Repo do
    use Ineffective

    @effect :in_transaction
    def lock(x \\\\ 1), do: x

    @handles_in_process :in_transaction
    def transaction(fun), do: fun.()

    @handles :in_transaction
    def anywhere(fun), do: fun.()
  end
  """

  defp unhandled?(body, others \\ "") do
    :in_transaction in effects("def run, do: #{body}\n#{others}", @repo)
  end

  test "code which stays in the process is handled" do
    for call <- [
          "Repo.transaction(&Repo.lock/0)",
          "Repo.transaction(fn -> Enum.map([1], &Repo.lock/1) end)",
          "Repo.transaction(fn -> [1] |> Stream.map(&Repo.lock/1) |> Enum.to_list() end)",
          "Repo.transaction(fn -> Repo.transaction(&Repo.lock/0) end)",
          "Repo.transaction(fn -> (try do Repo.lock() rescue _ -> 1 end) end)",
          "Repo.transaction(fn -> Repo.anywhere(&Repo.lock/0) end)"
        ] do
      refute unhandled?(call), call
    end
  end

  test "code which leaves the call is not" do
    assert unhandled?("Repo.transaction(fn -> &Repo.lock/0 end).()")

    assert unhandled?(
             "Repo.transaction(fn -> Stream.map([1], &Repo.lock/1) end) |> Enum.to_list()"
           )

    assert unhandled?("{Repo.transaction(fn -> 1 end), Repo.lock()}")
  end

  @children [
    "spawn(@)",
    "spawn_link(@)",
    "spawn_monitor(@)",
    ":erlang.spawn_opt(@, [:link])",
    "Task.start(@)",
    "Task.async(@) |> Task.await()",
    "Task.async_stream([1], fn _ -> (@).() end) |> Enum.to_list()",
    "Task.Supervisor.async(Tasks, @)",
    "Task.Supervisor.start_child(Tasks, @)",
    "Agent.start_link(@)",
    "Agent.update(Agents, fn _ -> (@).() end)",
    "GenServer.call(Server, {:run, @})",
    "send(self(), {:run, @})",
    "Process.send_after(self(), {:run, @}, 10)",
    ":timer.apply_after(10, @)",
    ":ets.insert(:callbacks, {:run, @})"
  ]

  test "an effect in another process is not handled" do
    for child <- @children do
      call = String.replace(child, "@", "fn -> Repo.lock() end")
      assert unhandled?(call), call
      assert unhandled?("Repo.transaction(fn -> #{call} end)"), call
      refute unhandled?("Repo.anywhere(fn -> #{call} end)"), call
    end
  end

  test "another process can handle it by itself" do
    for child <- @children do
      call = String.replace(child, "@", "fn -> Repo.transaction(&Repo.lock/0) end")
      refute unhandled?(call), call
      refute unhandled?("Repo.transaction(fn -> #{call} end)"), call
    end
  end

  test "other processes are no problem without the effect" do
    for child <- @children do
      call = "Repo.transaction(fn -> #{String.replace(child, "@", "fn -> 1 end")} end)"
      refute unhandled?(call), call

      call =
        "Repo.transaction(fn -> {Repo.lock(), #{String.replace(child, "@", "fn -> 1 end")}} end)"

      refute unhandled?(call), call
    end
  end

  test "a callback may pass through other functions" do
    others = "defp child(f), do: spawn(f)\ndefp wrap(f), do: child(fn -> f.() end)"

    refute unhandled?("Repo.transaction(fn -> 1 end) && wrap(fn -> 1 end)", others)
    assert unhandled?("Repo.transaction(fn -> child(&Repo.lock/0) end)", others)
    assert unhandled?("Repo.transaction(fn -> wrap(&Repo.lock/0) end)", others)

    refute unhandled?(
             "Repo.transaction(fn -> wrap(fn -> Repo.transaction(&Repo.lock/0) end) end)",
             others
           )

    # The callback runs in both.
    others = "defp both(f), do: {f.(), spawn(f)}"
    assert unhandled?("Repo.transaction(fn -> both(&Repo.lock/0) end)", others)

    # The handler is between two processes.
    assert unhandled?("spawn(fn -> Repo.transaction(fn -> spawn(&Repo.lock/0) end) end)")
  end

  test "a handler is trusted to call what it is given in the same process" do
    others = """
    @handles_in_process :in_transaction
    def tx(f), do: (send(self(), f); f.(); spawn(fn -> Repo.lock() end) && 1)
    """

    # The process it starts by itself is a different matter.
    assert unhandled?("tx(fn -> 1 end)", "use Ineffective\n" <> others)
    others = String.replace(others, "Repo.lock()", "1")
    refute unhandled?("tx(&Repo.lock/0)", "use Ineffective\n" <> others)
    assert unhandled?("tx(fn -> spawn(&Repo.lock/0) end)", "use Ineffective\n" <> others)
  end

  test "a handler is trusted even if it is too dynamic to follow" do
    others = """
    use Ineffective
    @handles_in_process :in_transaction
    def tx(f, run) do
      apply(:ets.first(:a), :ets.first(:a), [1])
      run.(fn g -> spawn(g) end)
      f.()
    end
    """

    refute unhandled?("tx(&Repo.lock/0, & &1)", others)
    assert unhandled?("tx(fn -> spawn(&Repo.lock/0) end, & &1)", others)
  end

  test "are handled by functions which also call unknown code" do
    others = """
    def tx(f), do: (apply(:ets.first(:a), :ets.first(:a), [1]); Repo.transaction(f))
    def any(f), do: (apply(:ets.first(:a), :ets.first(:a), [1]); Repo.anywhere(f))
    def both(f, g), do: (tx(f); g.())
    """

    refute unhandled?("tx(&Repo.lock/0)", others)
    assert unhandled?("tx(fn -> spawn(&Repo.lock/0) end)", others)
    refute unhandled?("any(fn -> spawn(&Repo.lock/0) end)", others)
    assert unhandled?("both(&Repo.lock/0, &Repo.lock/0)", others)
    assert unhandled?("both(fn -> 1 end, &Repo.lock/0)", others)
  end

  test "code which is not known could be in any process" do
    assert unhandled?("Repo.transaction(fn -> Missing.run(&Repo.lock/0) end)")

    # So many callbacks that it is forgotten which one is used where.
    fields = Enum.map_join(1..40, ", ", &"f#{&1}: &Repo.lock/0")
    calls = Enum.map_join(1..39, "; ", &"m.f#{&1}.()")
    others = "defp many(m), do: (#{calls}; spawn(m.f40))"
    assert unhandled?("Repo.transaction(fn -> many(%{#{fields}}) end)", others)

    # Whatever is in this message may call everything else in it.
    call = "Repo.transaction(fn -> spawn(fn -> hd(tl(:erlang.element(1, x))).() end) end)"
    assert unhandled?("go({[1, &Repo.lock/0]})", "defp go(x), do: #{call}")
  end

  test "can be declared in the configuration and in Erlang" do
    code = """
    defmodule Repo do
      def lock, do: 1
      def transaction(f), do: f.()
    end
    defmodule Sample do
      def here, do: Repo.transaction(&Repo.lock/0)
      def child, do: Repo.transaction(fn -> spawn(&Repo.lock/0) end)
    end
    """

    modules = compile(code)
    ids = [{Sample, :here, 0}, {Sample, :child, 0}]

    options = [
      effects: [in_transaction: ["Repo.lock/0"]],
      handles_in_process: [in_transaction: ["Repo.transaction/1"]]
    ]

    effects = Ineffective.infer(ids, options(modules, options))
    refute is_map_key(effects[{Sample, :here, 0}].labels, :in_transaction)
    assert is_map_key(effects[{Sample, :child, 0}].labels, :in_transaction)

    # What Elixir code leaves in the module is the same as the attribute in Erlang.
    attributes = """
    defmodule Repo do
      Module.register_attribute(__MODULE__, :ineffective, persist: true, accumulate: true)
      @ineffective {{:lock, 0}, [:in_transaction], []}
      @ineffective {{:transaction, 1}, [], [in_process: :in_transaction]}
    """

    code = String.replace(code, "defmodule Repo do\n", attributes)
    effects = Ineffective.infer(ids, options(compile(code)))
    refute is_map_key(effects[{Sample, :here, 0}].labels, :in_transaction)
    assert is_map_key(effects[{Sample, :child, 0}].labels, :in_transaction)

    # Only for effects of a project's own.
    assert_raise ArgumentError, ~r/unknown effect :message/, fn ->
      Ineffective.infer(ids, options(modules, handles_in_process: [message: ["Repo.lock/0"]]))
    end
  end

  test "is part of the signature" do
    id = {Repo, :transaction, 1}
    %{^id => effects} = Ineffective.infer([id], options(compile(@repo)))

    assert Ineffective.Report.signature(id, effects) =~
             "calling argument 1, except for :in_transaction in the same process"
  end

  test "violations show the handler and where the process is started" do
    code = """
    #{@repo}
    defmodule Shop do
      def order do
        Repo.transaction(fn ->
          spawn(fn -> Repo.lock() end)
        end)
      end
    end
    """

    options = options(compile(code), effects: [in_transaction: []])
    [violation] = Ineffective.check([Shop], [{"Shop", deny: [:in_transaction]}], options)
    assert violation.function == {Shop, :order, 0}
    text = Ineffective.Report.explain(violation.function, violation.origin)

    assert text =~ "Shop.order/0 calls Repo.transaction/1"
    assert text =~ "a function in Shop.order/0 calls :erlang.spawn/1"
    assert text =~ "a function in Shop.order/0 calls Repo.lock/0"
    assert text =~ "Repo.lock/1 is declared to have the effect"
  end
end
