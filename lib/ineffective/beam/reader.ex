defmodule Ineffective.Beam.Reader do
  @moduledoc """
  Reads modules in other processes, before anything is asked about them.

  One module after the other is needed while effects are inferred, and most are called by one that
  was needed before. So once a module is needed, those it calls are read as well. Not all of them
  will be needed, which makes no difference but for the time it takes.

  Whoever needs a module only waits for it if it is being read already, and reads it otherwise.
  Nothing is read ahead until some modules were needed: with only a few, it would not be faster.
  """

  use GenServer

  @type read :: (module -> {result :: term, called :: [module]})

  @doc "Starts that many processes, which read modules once more than `few` were needed."
  @spec start_link(read, pos_integer, non_neg_integer) :: GenServer.on_start()
  def start_link(read, count, few), do: GenServer.start_link(__MODULE__, {read, count, few})

  @doc "Stops to read. Nothing is done by any of the processes afterwards."
  @spec stop(pid) :: :ok
  def stop(reader), do: GenServer.stop(reader)

  @doc "Returns the result of reading a module which is needed."
  @spec fetch(pid, module, read) :: term
  def fetch(reader, module, read) do
    {result, called} =
      case GenServer.call(reader, {:fetch, module}, :infinity) do
        :unread -> read.(module)
        {:ok, outcome} -> outcome
        {:error, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      end

    GenServer.cast(reader, {:prepare, called})
    result
  end

  @impl true
  def init({read, count, few}) do
    reader = self()
    workers = for _ <- 1..count, do: spawn_link(fn -> work(reader, read) end)

    # `modules` has what is known about each module: that it is being read, who waits for it, what
    # came out, or that it is read by whoever needs it. Those in `next` may be there as well.
    {:ok, %{workers: workers, idle: workers, next: [], modules: %{}, few: few}}
  end

  @impl true
  def handle_call({:fetch, module}, from, state) do
    case state.modules do
      %{^module => {:done, outcome}} ->
        {:reply, outcome, state}

      %{^module => {:reading, waiting}} ->
        {:noreply, put(state, module, {:reading, [from | waiting]})}

      %{} ->
        {:reply, :unread, put(state, module, :needed)}
    end
  end

  # The most recent ones come first, as functions are followed into those they call.
  @impl true
  def handle_cast({:prepare, modules}, state) do
    new = Enum.reject(modules, &is_map_key(state.modules, &1))
    {:noreply, assign(%{state | next: new ++ state.next})}
  end

  @impl true
  def handle_info({:read, worker, module, outcome}, state) do
    {:reading, waiting} = state.modules[module]
    Enum.each(waiting, &GenServer.reply(&1, outcome))
    {:noreply, assign(put(%{state | idle: [worker | state.idle]}, module, {:done, outcome}))}
  end

  @impl true
  def terminate(_reason, state) do
    for worker <- state.workers do
      Process.unlink(worker)
      monitor = Process.monitor(worker)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^monitor, _, _, _} -> :ok
      end
    end
  end

  defp put(state, module, known), do: put_in(state.modules[module], known)

  # Until modules are read here, all that are known were needed.
  defp assign(%{modules: modules, few: few} = state) when map_size(modules) <= few, do: state

  defp assign(%{idle: [worker | idle], next: [module | next]} = state) do
    if is_map_key(state.modules, module) do
      assign(%{state | next: next})
    else
      send(worker, {:read, module})
      assign(put(%{state | idle: idle, next: next}, module, {:reading, []}))
    end
  end

  defp assign(state), do: state

  defp work(reader, read) do
    receive do
      {:read, module} -> send(reader, {:read, self(), module, outcome(read, module)})
    end

    work(reader, read)
  end

  # A module which is never needed must not do any harm.
  defp outcome(read, module) do
    {:ok, read.(module)}
  catch
    kind, reason -> {:error, kind, reason, __STACKTRACE__}
  end
end
