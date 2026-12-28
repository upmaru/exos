defmodule ExOS.Providers.Observers do
  @moduledoc """
  Keeps core connected to every enabled provider that has a host label, because the router
  sends requests to it and only the provider knows how they ended
  (`ExOS.Providers.Observation`).

  This does not depend on `ExOS.Providers`: a provider that serves a native protocol can
  have no operations, and the router serves it whether or not its check succeeds.

  Every few seconds this process reads the enabled set. A provider that is not enabled any
  more, or whose entry changed, loses its connection. One that ends is opened again after
  a moment. The provider keeps what core has not acknowledged.
  """
  use GenServer
  require Logger

  alias ExOS.Providers.{EnabledSet, Observation}

  @defaults [
    interval: :timer.seconds(5),
    retry: :timer.seconds(1),
    timeout: :timer.seconds(3),
    # The provider pings every 20 seconds.
    silence: :timer.seconds(60)
  ]

  @doc """
  Starts the connections. `:directory` holds the enabled set. Without it there are none.
  `:interval`, `:retry`, `:timeout` and `:silence` are in milliseconds.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    {:ok, tasks} = Task.Supervisor.start_link()
    opts = Keyword.merge(@defaults, opts)
    state = %{directory: opts[:directory], opts: opts, tasks: tasks, running: %{}, failed: %{}}
    {:ok, state, {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, %{directory: nil} = state), do: {:noreply, state}

  def handle_continue(:reconcile, state) do
    Process.send_after(self(), :reconcile, state.opts[:interval])
    enabled = enabled(state.directory)

    # A connection to a changed entry could report for the wrong host.
    {kept, ended} = Map.split_with(state.running, fn {id, one} -> enabled[id] == one.entry end)
    for {_, one} <- ended, do: stop(state, one)

    # One that ended a moment ago waits for its own retry.
    new = Map.drop(enabled, Map.keys(kept))
    running = Map.new(new, fn {id, entry} -> {id, start(state, entry)} end)
    failed = Map.take(state.failed, Map.keys(enabled))
    {:noreply, %{state | running: Map.merge(kept, running), failed: failed}}
  end

  @impl true
  def handle_info(:reconcile, state), do: {:noreply, state, {:continue, :reconcile}}

  def handle_info({ref, reason}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state, ref, reason)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state),
    do: {:noreply, ended(state, ref, :crashed)}

  def handle_info({:retry, id, entry}, state) do
    case state.running do
      %{^id => %{entry: ^entry, task: nil}} ->
        {:noreply, put_in(state.running[id], start(state, entry))}

      _ ->
        {:noreply, state}
    end
  end

  # Without the set nobody can say what is enabled. `ExOS.Providers` logs that.
  defp enabled(directory) do
    case EnabledSet.load(directory) do
      {:ok, entries} ->
        for {id, {:ok, %{label: label} = e}} <- entries, label, into: %{}, do: {id, e}

      {:error, _} ->
        %{}
    end
  end

  defp start(state, entry) do
    task =
      Task.Supervisor.async_nolink(state.tasks, fn -> Observation.run(entry, state.opts) end)

    %{entry: entry, task: task, since: now()}
  end

  defp stop(_, %{task: nil}), do: :ok

  defp stop(state, %{task: task}) do
    Process.demonitor(task.ref, [:flush])
    _ = Task.Supervisor.terminate_child(state.tasks, task.pid)
    :ok
  end

  defp ended(state, ref, reason) do
    case Enum.find(state.running, fn {_, one} -> match?(%{task: %{ref: ^ref}}, one) end) do
      {id, one} ->
        Process.send_after(self(), {:retry, id, one.entry}, state.opts[:retry])
        # A provider that is down would otherwise fill the log. After a good while it is news.
        known = if now() - one.since < state.opts[:silence], do: state.failed[id]

        if known != reason,
          do: Logger.warning("Provider #{id} cannot be observed: #{inspect(reason)}")

        %{
          state
          | running: Map.put(state.running, id, %{one | task: nil}),
            failed: Map.put(state.failed, id, reason)
        }

      nil ->
        state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
