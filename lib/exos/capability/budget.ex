defmodule ExOS.Capability.Budget do
  @moduledoc """
  Reserves capacity before dispatch commits an intent. The reservation follows
  the worker so losing its caller cannot free capacity while it is still running.
  A worker that resolves a plan holds the reservation in the same way, and the caller
  gets it back for the dispatch that follows.
  """
  use GenServer

  alias ExOS.CanonicalJSON

  @defaults %{max_concurrent: 8, per_principal: 2, timeout_ms: 5_000, max_output_bytes: 65_536}

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def limits do
    case Application.get_env(:exos, __MODULE__, @defaults) do
      %{max_concurrent: global, per_principal: per, timeout_ms: time, max_output_bytes: bytes} =
          limits
      when map_size(limits) == 4 and global in 1..64 and per in 1..global//1 and
             time in 1..300_000 and bytes in 1..4_194_304 ->
        {:ok, limits}

      _ ->
        {:rejected, :unavailable}
    end
  end

  def fits?(value, limits), do: byte_size(CanonicalJSON.encode!(value)) <= limits.max_output_bytes

  def reserve(context, fun) do
    with {:ok, limits} <- limits(),
         {:ok, lease} <- call({:reserve, context.principal, limits}) do
      try do
        fun.(lease, limits)
      after
        call({:release, lease})
      end
    end
  end

  def activate(lease), do: call({:activate, lease})

  @doc "Called by a planning worker, which then keeps the slot if its caller disappears."
  def hold(lease), do: call({:hold, lease})

  defp call(message) do
    GenServer.call(__MODULE__, message, :infinity)
  catch
    :exit, _ -> {:rejected, :unavailable}
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:reserve, principal, limits}, {owner, _}, leases) do
    if full?(leases, principal, limits) do
      {:reply, {:rejected, :limit_exceeded}, leases}
    else
      lease = Process.monitor(owner)
      {:reply, {:ok, lease}, Map.put(leases, lease, {principal, owner, :pending})}
    end
  end

  def handle_call({:hold, lease}, {worker, _}, leases) do
    with {principal, owner, :pending} <- Map.get(leases, lease),
         true <- Process.alive?(owner) do
      planning = {:planning, worker, Process.monitor(worker)}
      {:reply, :ok, Map.put(leases, lease, {principal, owner, planning})}
    else
      _ -> {:reply, {:rejected, :unavailable}, leases}
    end
  end

  def handle_call({:activate, lease}, {worker, _}, leases) do
    with {principal, owner, state} when state != :active <- Map.get(leases, lease),
         true <- Process.alive?(owner) do
      planned(state)
      monitor = Process.monitor(worker)
      Process.demonitor(lease, [:flush])
      active = Map.put(Map.delete(leases, lease), monitor, {principal, worker, :active})
      {:reply, :ok, active}
    else
      _ -> {:reply, {:rejected, :unavailable}, leases}
    end
  end

  # A caller that releases has the plan or has stopped its worker.
  def handle_call({:release, lease}, _from, leases) do
    with {_, _, state} <- Map.get(leases, lease), do: planned(state)
    Process.demonitor(lease, [:flush])
    {:reply, :ok, Map.delete(leases, lease)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, leases) do
    leases =
      case Map.pop(leases, ref) do
        # The caller is gone and its plan still runs.
        {{principal, _, {:planning, worker, monitor}}, rest} ->
          Map.put(rest, monitor, {principal, worker, :active})

        {nil, _} ->
          Map.new(leases, &finish_plan(&1, ref))

        {_, rest} ->
          rest
      end

    {:noreply, leases}
  end

  defp finish_plan({lease, {principal, owner, {:planning, _, ref}}}, ref),
    do: {lease, {principal, owner, :pending}}

  defp finish_plan(entry, _), do: entry

  defp planned({:planning, _, monitor}), do: Process.demonitor(monitor, [:flush])
  defp planned(_), do: true

  defp full?(leases, principal, limits) do
    used = Enum.count(leases, fn {_, {key, _, _}} -> key == principal end)
    active = DynamicSupervisor.count_children(ExOS.DispatchWorkers).active

    used >= limits.per_principal or max(map_size(leases), active) >= limits.max_concurrent
  end
end
