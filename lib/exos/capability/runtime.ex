defmodule ExOS.Capability.Runtime do
  @moduledoc "Reconcile durable intents and the reader key before publishing an empty registry and starting workers."
  use Supervisor
  require Logger

  alias ExOS.Capability.{Audit, Budget, Registry}
  alias ExOS.Journal
  alias ExOS.Journal.Replay

  def start_link(_) do
    with {:ok, _} <- Replay.verify(),
         :ok <- Audit.reconcile(),
         :ok <- Journal.sync_reader_key() do
      Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)
    end
  end

  @impl true
  def init(:ok) do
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
        Registry
      ],
      strategy: :one_for_all,
      max_restarts: 0
    )
  end
end
