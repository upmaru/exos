defmodule ExOS.Capability.Runtime do
  @moduledoc """
  Import spooled output, reconcile durable intents, end the governed writes that waited and
  adopt the reader key, before publishing an empty registry and starting workers.
  """
  use Supervisor
  require Logger

  alias ExOS.Capability.{Audit, Budget, Governance, Registry}
  alias ExOS.Executions
  alias ExOS.Executions.Pending
  alias ExOS.Journal
  alias ExOS.Journal.{Collector, Replay}

  def start_link(_) do
    with {:ok, _} <- Replay.verify(),
         {:ok, attempts} <- Collector.recover(),
         :ok <- Audit.reconcile(Enum.map(attempts, & &1.execution_id)),
         :ok <- Executions.end_lost(),
         :ok <- Journal.sync_reader_key() do
      Supervisor.start_link(__MODULE__, attempts, name: __MODULE__)
    end
  end

  @impl true
  def init(attempts) do
    sources = for key <- [ExOS.Dispatcher, Governance], do: Application.get_env(:exos, key)

    unless Enum.any?(sources, &(is_map(&1) and map_size(&1) > 0)),
      do: Logger.warning("No capability policy installed. Capability dispatch is disabled.")

    # Escalate child failure to the parent so the entire runtime starts
    # through reconciliation, with no surviving workers or reservations.
    Supervisor.init(
      [
        {Elixir.Registry, keys: :duplicate, name: ExOS.Process.Instances},
        {Task.Supervisor, name: ExOS.DispatchWorkers, max_children: 64},
        Budget,
        Registry,
        {Elixir.Registry, keys: :unique, name: Pending.Names},
        {DynamicSupervisor, name: Pending.Supervisor, max_children: 64},
        {Task.Supervisor, name: Collector},
        {Task, fn -> Enum.each(attempts, &(:ok = Collector.start(&1))) end}
      ],
      strategy: :one_for_all,
      max_restarts: 0
    )
  end
end
