defmodule ExOS.Application do
  @moduledoc false
  use Application
  require Logger

  alias ExOS.Capability.Approvals
  alias ExOS.{Crypto, StateDirectory}
  alias ExOS.Executions.Snapshot
  alias ExOS.Web.Endpoint

  @impl true
  def start(_type, _args) do
    with :ok <- Crypto.check(), do: start_core()
  end

  defp start_core do
    {:ok, version} = :application.get_key(:exos, :vsn)
    Logger.info("Starting ExOS #{version}")

    :ok = prepare!()
    :ok = Approvals.create_plan_key()
    :ok = Snapshot.create_key()

    children = [
      ExOS.Repo,
      {Ecto.Migrator,
       repos: [ExOS.Repo],
       migrator: &ExOS.Repo.migrate/3,
       skip: not Application.get_env(:exos, :migrate_on_start, false)},
      {Phoenix.PubSub, name: ExOS.PubSub},
      {ExOS.Gateway.Keys, seed_file: Application.get_env(:exos, :seed_file)},
      ExOS.Journal.Writer,
      ExOS.Capability.Runtime,
      {ExOS.Policy.Store, Application.get_env(:exos, ExOS.Policy.Store, [])},
      {ExOS.Journal.Signer, file: Application.get_env(:exos, :checkpoint_key_file)},
      ExOS.Journal.Retention,
      {ExOS.Providers, Application.get_env(:exos, ExOS.Providers, [])},
      {ExOS.Providers.Observers, Application.get_env(:exos, ExOS.Providers, [])},
      {ExOS.Executions.Follower, Application.get_env(:exos, ExOS.Providers, [])},
      ExOS.Catalog,
      Endpoint
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: ExOS.Supervisor) do
      :ok = secure_socket!()
      {:ok, pid}
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    Endpoint.config_change(changed, removed)
    :ok
  end

  defp prepare! do
    database = Application.fetch_env!(:exos, ExOS.Repo)[:database]
    require_private = Application.get_env(:exos, :require_private_state, false)

    with :ok <- StateDirectory.prepare_database(database, require_private),
         :ok <- maybe_socket(&StateDirectory.prepare_socket/1) do
      :ok
    else
      {:error, reason} -> raise "ExOS cannot prepare its state: #{inspect(reason)}"
    end
  end

  defp secure_socket! do
    mode = Application.get_env(:exos, :socket_mode, 0o660)

    case maybe_socket(&StateDirectory.secure_socket(&1, mode)) do
      :ok -> :ok
      {:error, reason} -> raise "ExOS cannot secure its HTTP socket: #{inspect(reason)}"
    end
  end

  defp maybe_socket(fun) do
    endpoint = Application.get_env(:exos, Endpoint, [])

    case {endpoint[:server], get_in(endpoint, [:http, :ip])} do
      {true, {:local, path}} -> fun.(path)
      _ -> :ok
    end
  end
end
