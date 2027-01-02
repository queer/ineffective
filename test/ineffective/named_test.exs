defmodule Ineffective.NamedTest do
  # Functions given as `{module, name, args}`, by which most of them are given to supervisors.
  use Ineffective.EffectCase

  @others """
  defmodule Provider do
    use Ineffective
    @effect :pay
    def pay(), do: 1
    @effect :pay
    def pay(_repo, _changes), do: 1
    def free(_, _), do: 1
  end
  defmodule Repo do
    def tx(x), do: x
    def run(_, _, _, _), do: 1
  end
  defmodule Worker do
    use GenServer
    def start_link(x), do: GenServer.start_link(__MODULE__, x)
    def init(x) do
      Provider.pay()
      {:ok, x}
    end
  end
  defmodule Quiet do
    use GenServer
    def start_link(x), do: GenServer.start_link(__MODULE__, x)
    def init(x), do: {:ok, x}
  end
  """

  defp infer(code, options \\ []) do
    modules = compile("#{@others}\ndefmodule Sample do\n#{code}\nend")
    options = Keyword.merge([effects: [pay: []], assume: [{"Repo", [:net]}]], options)

    [{_, effects}] =
      Map.to_list(Ineffective.infer([{Sample, :run, 0}], options(modules, options)))

    Enum.sort(Map.keys(effects.labels))
  end

  describe "given to an assumed function" do
    test "count as called" do
      assert infer("def run, do: Repo.tx({Provider, :pay, []})") == [:net, :pay]
      assert infer("def run, do: Repo.run(1, Provider, :pay, [])") == [:net, :pay]
      assert infer("def run, do: Repo.tx({Provider, :free, []})") == [:net]

      nested = "%{operations: [{:a, {:run, {Provider, :pay, []}}}], names: %{a: 1}}"
      assert infer("def run, do: Repo.tx(#{nested})") == [:net, :pay]
    end

    test "count as called without arguments next to them" do
      for named <- [
            "{Provider, :pay}",
            "{Provider, :pay, 0}",
            "{Provider, {:pay, []}}",
            "{:job, Provider, :pay}",
            "[Provider, :pay]",
            "%{module: Provider, function: :pay}",
            "[module: Provider, function: :pay, args: []]"
          ] do
        assert infer("def run, do: Repo.tx(#{named})") == [:net, :pay], named
        assert :pay in infer("def run, do: send(self(), #{named})"), named
      end

      assert infer("def run, do: Repo.tx({Provider, :free})") == [:net]
      assert infer("def run, do: Repo.tx({Provider, :other})") == [:net]
      assert infer("def run, do: Repo.tx({:pay, Provider})") == [:net]
    end

    test "may depend on a caller without arguments next to them" do
      for named <- [
            "{m, f}",
            "{m, {f, []}}",
            "%{module: m, function: f}",
            "[module: m, function: f]"
          ] do
        step = "def step(m, f), do: send(self(), #{named})"
        assert :pay in infer("def run, do: step(Provider, :pay)\n#{step}"), named
        refute :pay in infer("def run, do: step(Provider, :free)\n#{step}"), named
      end
    end

    test "may be called with more arguments, but not with less" do
      assert infer("def run, do: Repo.tx({Provider, :pay, [1]})") == [:net, :pay]
      assert infer("def run, do: Repo.tx({Provider, :pay, [1, 2, 3]})") == [:net]
    end

    test "may depend on a caller" do
      step = "def step(m, f), do: Repo.tx(%{operations: [{:a, {m, f, []}}]})"

      assert infer("def run, do: step(Provider, :pay)\n#{step}") == [:net, :pay]
      assert infer("def run, do: step(Provider, :free)\n#{step}") == [:net]

      assert infer("def run, do: pass({Provider, :pay, []})\ndef pass(x), do: Repo.tx(x)") == [
               :net,
               :pay
             ]

      each = "def run, do: Enum.each([Provider], fn m -> Repo.tx({m, :pay, []}) end)"
      assert :pay in infer(each)
    end

    test "are uncertain if they are not known" do
      step = "def step(m), do: Repo.tx({m, :pay, []})"

      assert :dynamic in infer("def run, do: Repo.tx({Process.get(:m), :pay, []})")
      assert :dynamic in infer("def run, do: step(Process.get(:m))\n#{step}")
      assert :dynamic in infer("def run, do: Repo.tx({Provider, Process.get(:f), []})")

      # All that is known about the module is which function returns it.
      assert :dynamic in infer("""
             def run do
               {{{{{{{{module}}}}}}}} = nested(fn _ -> Provider end)
               Repo.tx({module, :pay, []})
             end

             def nested(f), do: {{{{{{{{f.(1)}}}}}}}}
             """)

      assert :unavailable in infer("def run, do: Repo.tx({Missing, :pay, []})")
    end

    test "are not confused with other data" do
      assert infer("def run, do: Repo.tx({Provider, 1, :pay})") == [:net]
      assert infer("def run, do: Repo.tx({:ok, :pay, [1]})") == [:net]
      assert infer("def run, do: Repo.tx({Provider, :missing, []})") == [:net]
      refute :dynamic in infer("def run, do: Repo.tx({Process.get(:a), Process.get(:b), []})")
    end

    test "are not called if it does not call anything" do
      code = "def run, do: Repo.tx({Provider, :pay, []})"
      assert infer(code, assume: [{"Repo", [:net], leaf: true}]) == [:net]
    end
  end

  test "are checked by rules for callbacks" do
    code = """
    defmodule Shop do
      def paid, do: Repo.tx({Provider, :pay, []})
      def free, do: Repo.tx({Provider, :free, []})
    end
    """

    modules = compile(@others <> code)
    rules = [{"Repo.tx/1", callbacks: [deny: [:pay]]}]
    options = options(modules, effects: [pay: []], assume: [{"Repo", [:net]}])

    assert [%{function: {Shop, :paid, 0}, effect: :pay, callback?: true}] =
             Ineffective.check([Shop], rules, options)
  end

  test "count when they are sent or stored" do
    assert :pay in infer("def run, do: send(self(), {Provider, :pay, []})")
    assert :pay in infer("def run, do: :ets.insert(:table, {:key, {Provider, :pay, []}})")
    assert :pay in infer("def run, do: spawn(fn -> send(self(), {Provider, :pay, []}) end)")
    assert :pay in infer("def run, do: :timer.apply_after(1, Provider, :pay, [])")
  end

  test "are given nothing but their arguments when a process runs them" do
    assert :pay in infer("def run, do: spawn(Provider, :pay, [])")
    refute :pay in infer("def run, do: spawn(Provider, :free, [&Provider.pay/0, 1])")
  end

  test "are plain data in a message if they are not known" do
    refute :dynamic in infer("def run, do: send(self(), {Process.get(:m), :pay, []})")
    # The name of a table looks like one of a module.
    labels = infer("def run, do: :ets.insert(:table, {MyApp.Table, :pay, [1]})")
    refute :unavailable in labels
  end

  test "are unknown functions in a message if their module or name is made of text" do
    assert :dynamic in infer(
             "def run, do: send(self(), {Module.concat([Process.get(:x)]), :start_link, [1]})"
           )

    assert :dynamic in infer(
             "def run, do: send(self(), {Worker, String.to_atom(Process.get(:x)), [1]})"
           )

    steps = "def step(m, f), do: :ets.insert(:table, {:key, {m, f, [1]}})"

    assert :dynamic in infer(
             "def run, do: step(String.to_atom(Process.get(:x)), :start_link)\n#{steps}"
           )

    assert :dynamic in infer(
             "def run, do: step(Worker, String.to_existing_atom(Process.get(:x)))\n#{steps}"
           )

    assert :dynamic in infer("""
           def run do
             module = Module.concat([Process.get(:x)])
             spawn(fn -> send(:peer, {module, :start_link, [1]}) end)
           end
           """)
  end

  test "are plain data in a message if no function fits, or if there are no arguments" do
    for data <- [
          "{String.to_atom(Process.get(:x)), :no_such_function, [1]}",
          "{String.to_atom(Process.get(:x)), :start_link, [1, 2, 3, 4, 5, 6, 7, 8, 9]}",
          "{Worker, String.to_atom(Process.get(:x)), [1, 2, 3, 4, 5, 6, 7, 8, 9]}",
          "{:ok, String.to_atom(Process.get(:x)), [1]}",
          "{String.to_atom(Process.get(:x)), String.to_atom(Process.get(:x)), [1]}",
          # As in syntax trees.
          "{String.to_atom(Process.get(:x)), :start_link, []}",
          "{Worker, String.to_atom(Process.get(:x)), []}",
          "{node(), :start_link, [1]}"
        ] do
      refute :dynamic in infer("def run, do: send(self(), #{data})"), data
    end
  end

  test "results of a given module are those of the function with as many parameters" do
    others = """
    defmodule Maker do
      def make(_), do: &Provider.pay/0
      def make(_, _), do: &Provider.free/2
    end
    """

    given = "def give(m, x), do: Repo.tx({:ok, [x: %{y: {1, [m.make(1, 2)]}}]})"
    one = "def give(m, x), do: Repo.tx({:ok, [x: %{y: {1, [m.make(x)]}}]})"

    refute :pay in infer("def run, do: give(Sample.Maker, 1)\n#{given}\n#{others}")
    assert :pay in infer("def run, do: give(Sample.Maker, 1)\n#{one}\n#{others}")
  end

  describe "supervisors" do
    @start "Supervisor.start_link(children, strategy: :one_for_one)"

    test "start children given as a module, with an argument, or as a map" do
      for child <- [
            "Worker",
            "{Worker, 1}",
            "%{id: 1, start: {Worker, :start_link, [1]}}",
            "Supervisor.child_spec({Worker, 1}, id: 1)",
            "%{id: 1, start: {Task, :start_link, [Provider, :pay, []]}}"
          ] do
        assert {child, true} ==
                 {child,
                  :pay in infer("def run do\nchildren = [Quiet, #{child}]\n#{@start}\nend")}
      end

      refute :pay in infer("def run do\nchildren = [Quiet, {Quiet, 1}]\n#{@start}\nend")
    end

    test "start children of another module, or depending on a caller" do
      others = """
      defmodule Nested do
        use Supervisor
        def start_link(x), do: Supervisor.start_link(__MODULE__, x)
        def init(_), do: Supervisor.init([{Worker, 1}], strategy: :one_for_one)
      end
      """

      assert :pay in infer("def run do\nchildren = [Sample.Nested]\n#{@start}\nend\n#{others}")

      given =
        "def start(m) do\nchildren = [%{id: 1, start: {m, :start_link, [1]}}]\n#{@start}\nend"

      assert :pay in infer("def run, do: start(Worker)\n#{given}")
      refute :pay in infer("def run, do: start(Quiet)\n#{given}")
    end

    test "start children later on" do
      assert :pay in infer("def run, do: DynamicSupervisor.start_child(Sample, {Worker, 1})")
      refute :pay in infer("def run, do: DynamicSupervisor.start_child(Sample, {Quiet, 1})")
    end
  end
end
