defmodule ExOS.Capability.Runtime do
  @moduledoc "Import spooled output and reconcile durable intents and the reader key before publishing an empty registry and starting workers."
  use Supervisor
  require Logger

  alias ExOS.Capability.{Audit, Budget, Registry}
  alias ExOS.Journal
  alias ExOS.Journal.{Collector, Replay}

  def start_link(_) do
    with {:ok, _} <- Replay.verify(),
         {:ok, attempts} <- Collector.recover(),
         :ok <- Audit.reconcile(Enum.map(attempts, & &1.execution_id)),
         :ok <- Journal.sync_reader_key() do
      Supervisor.start_link(__MODULE__, attempts, name: __MODULE__)
    end
  end

  @impl true
  def init(attempts) do
    case Application.get_env(:exos, ExOS.Dispatcher) do
      policy when is_map(policy) and map_size(policy) > 0 -> :ok
      _ -> Logger.warning("No capability policy installed. Capability dispatch is disabled.")
    end

    # Escalate child failure to the parent so the entire runtime starts
    # through reconciliation, with no surviving workers or reservations.
    Supervisor.init(
      [
        {Elixir.Registry, keys: :duplicate, name: ExOS.Process.Instances},
        {Task.Supervisor, name: ExOS.DispatchWorkers, max_children: 64},
        Budget,
        Registry,
        {Task.Supervisor, name: Collector},
        {Task, fn -> Enum.each(attempts, &(:ok = Collector.start(&1))) end}
      ],
      strategy: :one_for_all,
      max_restarts: 0
    )
  end
end
