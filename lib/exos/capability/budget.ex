defmodule ExOS.Capability.Budget do
  @moduledoc """
  Reserves capacity before dispatch commits an intent. The reservation follows
  the worker so losing its caller cannot free capacity while it is still running.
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

  def handle_call({:activate, lease}, {worker, _}, leases) do
    with {principal, owner, :pending} <- Map.get(leases, lease),
         true <- Process.alive?(owner) do
      monitor = Process.monitor(worker)
      Process.demonitor(lease, [:flush])
      active = Map.put(Map.delete(leases, lease), monitor, {principal, worker, :active})
      {:reply, :ok, active}
    else
      _ -> {:reply, {:rejected, :unavailable}, leases}
    end
  end

  def handle_call({:release, lease}, _from, leases) do
    Process.demonitor(lease, [:flush])
    {:reply, :ok, Map.delete(leases, lease)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, leases), do: {:noreply, Map.delete(leases, ref)}

  defp full?(leases, principal, limits) do
    used = Enum.count(leases, fn {_, {key, _, _}} -> key == principal end)
    active = DynamicSupervisor.count_children(ExOS.DispatchWorkers).active

    used >= limits.per_principal or max(map_size(leases), active) >= limits.max_concurrent
  end
end
