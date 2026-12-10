defmodule ExOS.DataCase do
  @moduledoc """
  Tests that touch the repository. The journal writer runs in its own process, so
  database tests are synchronous and share the sandbox connection.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import Ecto.Query
      import ExOS.DataCase
      import ExOS.GatewayFixtures
      alias ExOS.Repo
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(ExOS.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end
end
