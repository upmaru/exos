defmodule ExOS.ProviderKit.Follower do
  @moduledoc """
  Follows accepted work to its end, so that its receipt has the outcome even if nobody
  reads it in time. A backend can forget an operation soon after its end.

  Each receipt in the stage `accepted` has one process that asks the handler's
  `c:ExOS.ProviderKit.Handler.lookup/3`, one time after another, and stores the end. It
  never submits. After a start it goes on with the receipts that are still `accepted`,
  but only those of the current binding and contract.
  """
  use GenServer
  alias ExOS.ProviderKit.{Operations, Receipts}

  # Between two lookups. Incus keeps an operation for five seconds after its end, so a
  # connection that was lost has to be tried again well within that.
  @pause 1_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    # A process that follows ends with this one, and this one learns when it ended.
    Process.flag(:trap_exit, true)
    # Before the stored ones are listed, so that none is missed in between.
    {:ok, _} = Registry.register(config.observers, :observers, nil)
    {:ok, %{config: config, followed: %{}, again: MapSet.new()}, {:continue, :resume}}
  end

  @impl true
  def handle_continue(:resume, state), do: {:noreply, resume(state)}

  @impl true
  def handle_info(:resume, state), do: {:noreply, resume(state)}

  def handle_info({:receipt, %{"id" => id, "stage" => "accepted"}}, state),
    do: {:noreply, follow(state, id)}

  # A process ends normally once its receipt is not `accepted` any more. After any other
  # end, or if the receipt was accepted again in the meantime, it is followed again.
  def handle_info({:EXIT, pid, reason}, state) do
    {id, followed} = Map.pop(state.followed, pid)

    if id && (reason != :normal or id in state.again),
      do: Process.send_after(self(), {:again, id}, @pause)

    {:noreply, %{state | followed: followed, again: MapSet.delete(state.again, id)}}
  end

  def handle_info({:again, id}, state), do: {:noreply, follow(state, id)}
  def handle_info(_, state), do: {:noreply, state}

  defp resume(%{config: config} = state) do
    case receipts(fn -> Receipts.accepted(config.receipts) end) do
      {:ok, ids} ->
        Enum.reduce(ids, state, &follow(&2, &1))

      {:error, _} ->
        Process.send_after(self(), :resume, @pause)
        state
    end
  end

  defp follow(%{config: config, followed: followed} = state, id) do
    if id in Map.values(followed) do
      %{state | again: MapSet.put(state.again, id)}
    else
      pid = spawn_link(fn -> observe(config, id) end)
      %{state | followed: Map.put(followed, pid, id)}
    end
  end

  # Reads the receipt each time, because a reader of the receipt may have found the end.
  defp observe(config, id) do
    case receipts(fn -> Receipts.fetch(config.receipts, id) end) do
      {:ok, %{"stage" => "accepted"} = receipt} ->
        if Operations.same_binding?(config, receipt), do: ask(config, receipt)

      {:error, :guard_unavailable} ->
        Process.sleep(@pause)
        observe(config, id)

      _ ->
        :ok
    end
  end

  defp ask(config, %{"id" => id} = receipt) do
    changes = Operations.follow(config, receipt)
    if changes, do: store(config, id, changes)
    Process.sleep(@pause)
    observe(config, id)
  end

  # The backend may not say it again, so what it said is kept until it is on disk.
  defp store(config, id, changes) do
    with {:error, _} <- receipts(fn -> Receipts.record(config.receipts, id, changes) end) do
      Process.sleep(@pause)
      store(config, id, changes)
    end
  end

  # A disk that is slow for a moment must not end this process.
  defp receipts(call) do
    call.()
  catch
    :exit, _ -> {:error, :guard_unavailable}
  end
end
