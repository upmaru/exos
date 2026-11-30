defmodule ExOS.Application do
  @moduledoc false
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    {:ok, version} = :application.get_key(:exos, :vsn)
    Logger.info("Starting ExOS #{version}")
    Supervisor.start_link([], strategy: :one_for_one, name: ExOS.Supervisor)
  end
end
