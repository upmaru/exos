defmodule ExOS.Executions.Follower do
  @moduledoc """
  Finds out how the governed writes ended that a provider may have got.

  It looks for them in the database, every few seconds and right after a submission. So it
  goes on after a restart of ExOS, or if the answer to a submission was lost. It only reads
  receipts (`ExOS.Executions.Submitted`). **Nothing here can submit.**

  A write that became `indeterminate` is still asked for, a few every minute in turn and
  without an end, because a provider that comes back can know how it ended.

  Each write is asked for in a process of its own, a few at a time, so a provider that does
  not answer delays nobody else for long.
  """
  use GenServer

  alias ExOS.Executions.Submitted

  @interval :timer.seconds(2)
  @late_interval :timer.minutes(1)
  @timeout :timer.seconds(5)
  @concurrent 8
  # Of these, the most for writes that are `indeterminate`.
  @late 4

  @doc """
  Starts it. `:directory` holds the enabled providers. Without it there are no writes to
  follow. `:interval`, `:late_interval` and `:timeout` are in milliseconds.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Looks for open writes now. Does nothing if this process is away."
  @spec check() :: :ok
  def check, do: GenServer.cast(__MODULE__, :check)

  @impl true
  def init(opts) do
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      enabled?: opts[:directory] != nil,
      interval: Keyword.get(opts, :interval, @interval),
      late_interval: Keyword.get(opts, :late_interval, @late_interval),
      late_after: 0,
      timeout: Keyword.get(opts, :timeout, @timeout),
      tasks: tasks,
      running: %{},
      asked: %{}
    }

    if state.enabled?, do: Process.send_after(self(), :late, state.late_interval)
    {:ok, state, {:continue, :sweep}}
  end

  @impl true
  def handle_continue(:sweep, %{enabled?: false} = state), do: {:noreply, state}

  def handle_continue(:sweep, state) do
    Process.send_after(self(), :sweep, state.interval)
    {:noreply, follow(state)}
  end

  @impl true
  def handle_cast(:check, %{enabled?: false} = state), do: {:noreply, state}
  def handle_cast(:check, state), do: {:noreply, follow(state)}

  @impl true
  def handle_info(:sweep, state), do: {:noreply, state, {:continue, :sweep}}

  def handle_info(:late, state) do
    Process.send_after(self(), :late, state.late_interval)
    {:noreply, follow_late(state)}
  end

  def handle_info({ref, _}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | running: Map.delete(state.running, ref)}}
  end

  # A crash changes nothing. The next sweep asks again.
  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, %{state | running: Map.delete(state.running, ref)}}

  defp follow(state) do
    open = read(&Submitted.open/0)
    asked = Map.take(state.asked, open)
    busy = Map.values(state.running)

    # The ones that waited longest first, so that none is left out, however many there are.
    next =
      open
      |> Enum.reject(&(&1 in busy))
      |> Enum.sort_by(&Map.get(asked, &1, 0))
      |> Enum.take(@concurrent - length(busy))

    intents = if next == [], do: [], else: read(fn -> Submitted.intents(next) end)

    Enum.reduce(intents, %{state | asked: asked}, fn intent, state ->
      count = System.unique_integer([:monotonic, :positive])
      ask(%{state | asked: Map.put(state.asked, intent.sequence, count)}, intent)
    end)
  end

  # Goes on after the last one that it asked for, and from the end at once to the beginning.
  defp follow_late(state) do
    case min(@late, @concurrent - map_size(state.running)) do
      0 ->
        state

      room ->
        busy = Map.values(state.running)
        intents = read(fn -> in_turn(state.late_after, room) end)
        last = if intents == [], do: 0, else: List.last(intents).sequence

        intents
        |> Enum.reject(&(&1.sequence in busy))
        |> Enum.reduce(%{state | late_after: last}, &ask(&2, &1))
    end
  end

  defp in_turn(sequence, room) do
    later = Submitted.unresolved(sequence, room)
    left = room - length(later)
    first = if left > 0, do: Submitted.unresolved(0, left), else: []
    Enum.uniq_by(later ++ first, & &1.sequence)
  end

  defp ask(state, intent) do
    task =
      Task.Supervisor.async_nolink(state.tasks, fn -> Submitted.follow(intent, state.timeout) end)

    %{state | running: Map.put(state.running, task.ref, intent.sequence)}
  end

  # The database can be busy or away. Every write is still in it later.
  defp read(intents) do
    intents.()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end
end
