defmodule Ineffective.Beam.ReaderTest do
  # Compiling modules changes options of the whole VM, see `EffectCase.compile/1`.
  use ExUnit.Case, async: false

  alias Ineffective.{Beam, EffectCase, Solver}
  alias Ineffective.Beam.Reader

  # Reads names instead of modules: `calls` has those each one calls. Returns how to fetch one, too.
  defp start(calls, options \\ []) do
    test = self()
    result = options[:result] || (&{:read, &1})

    read = fn name ->
      send(test, {:started, name, self()})
      {result.(name), Map.get(calls, name, [])}
    end

    {:ok, reader} = Reader.start_link(read, options[:count] || 2, options[:few] || 0)
    {reader, &Reader.fetch(reader, &1, read)}
  end

  # It has received everything that was sent to it before once it answers this.
  defp wait_for(reader), do: :sys.get_state(reader)

  test "reads what is called by something needed, and nothing else" do
    {reader, fetch} = start(%{a: [:b], b: [:c], c: [:d]})
    test = self()
    assert fetch.(:a) == {:read, :a}
    assert_receive {:started, :a, ^test}
    assert_receive {:started, :b, other} when other != test
    wait_for(reader)
    refute_received {:started, :c, _}

    assert fetch.(:b) == {:read, :b}
    assert_receive {:started, :c, _}
    refute_received {:started, :b, _}
  end

  test "reads everything once" do
    {reader, fetch} = start(%{a: [:b, :c, :b], b: [:a, :c], c: [:a, :b]}, count: 3)
    for name <- [:a, :b, :c], do: assert(fetch.(name) == {:read, name})
    Reader.stop(reader)
    for name <- [:a, :b, :c], do: assert_received({:started, ^name, _})
    refute_received {:started, _, _}
  end

  test "reads nothing ahead until some were needed" do
    {reader, fetch} = start(%{a: [:x], b: [:y], c: []}, few: 2)
    fetch.(:a)
    fetch.(:b)
    wait_for(reader)
    refute_received {:started, :x, _}
    refute_received {:started, :y, _}
    fetch.(:c)
    assert_receive {:started, :x, _}
    assert_receive {:started, :y, _}
  end

  test "what is needed only waits for itself" do
    test = self()

    wait = fn name ->
      if self() != test do
        receive do
          :continue -> name
        end
      end
    end

    {reader, fetch} = start(%{start: [:a, :b]}, count: 1, result: wait)
    fetch.(:start)
    assert_receive {:started, :a, worker}
    assert fetch.(:c) == nil
    assert_receive {:started, :c, ^test}

    request = :gen_server.send_request(reader, {:fetch, :a})
    wait_for(reader)
    send(worker, :continue)
    assert {:reply, {:ok, {:a, []}}} = :gen_server.receive_response(request, 1000)
    assert_receive {:started, :b, ^worker}
  end

  test "failures only matter for what is needed" do
    {_, fetch} = start(%{a: [:broken]}, result: &if(&1 == :broken, do: raise("broken")))
    test = self()
    assert fetch.(:a) == nil
    assert_receive {:started, :broken, worker} when worker != test
    assert fetch.(:b) == nil
    assert_raise RuntimeError, "broken", fn -> fetch.(:broken) end
    refute_received {:started, :broken, _}
    assert fetch.(:c) == nil
  end

  test "nothing runs once it is stopped" do
    test = self()
    wait = fn _ -> if self() != test, do: Process.sleep(:infinity) end
    {reader, fetch} = start(%{start: [:a, :b]}, result: wait)
    fetch.(:start)
    assert_receive {:started, :a, first}
    assert_receive {:started, :b, second}
    assert Reader.stop(reader) == :ok
    refute Process.alive?(first) or Process.alive?(second)
  end

  test "modules leave no traces until they are needed" do
    modules =
      EffectCase.compile("""
      defmodule ReaderSample.Called do
        def run(fun), do: {DoesNotExist, fun.()}
      end

      defmodule ReaderSample.Other do
        def run, do: DoesNotExistEither
      end

      defmodule ReaderSample.First do
        def run, do: ReaderSample.Other.run()
      end

      defmodule ReaderSample do
        def run, do: ReaderSample.Called.run(fn -> send(self(), :hi) end)
      end
      """)

    [alone, ahead] =
      for start <- [& &1, &Beam.read_ahead(&1, 0)] do
        beam = modules |> Beam.new() |> start.()
        assert Beam.readable?(beam, ReaderSample.First)
        if beam.reader, do: wait_for_called(beam.reader)
        %{summaries: summaries} = Solver.run(beam, [{ReaderSample, :run, 0}])
        known = {summaries, Enum.sort(Beam.missing(beam)), Enum.sort(Beam.asked(beam))}
        Beam.delete(beam)
        known
      end

    assert alone == ahead

    assert {%{{ReaderSample, :run, 0} => %{effects: %{labels: %{message: _}}}}, missing, _} =
             alone

    assert DoesNotExist in missing
    refute DoesNotExistEither in missing
  end

  # There may be a single process, which reads one after the other. Every module calls `:erlang`.
  defp wait_for_called(reader) do
    Reader.fetch(reader, :erlang, fn _ -> {nil, []} end)
    assert {true, [_ | _]} = Reader.fetch(reader, ReaderSample.Other, &flunk("#{&1} is not read"))
  end
end
