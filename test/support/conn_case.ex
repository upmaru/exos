defmodule ExOS.ConnCase do
  @moduledoc "Endpoint tests through Phoenix.ConnTest, with a shared sandbox and a provisioned seed."

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      @endpoint ExOS.Web.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import ExOS.GatewayFixtures
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(ExOS.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
