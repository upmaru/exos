defmodule ExOS.ConnCase do
  @moduledoc "Endpoint tests through Phoenix.ConnTest, with a shared sandbox and a provisioned seed."

  use ExUnit.CaseTemplate

  alias ExOS.DataCase

  using do
    quote do
      @endpoint ExOS.Web.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import ExOS.GatewayFixtures
    end
  end

  setup tags do
    shared = [shared: not tags[:async]]
    owner = DataCase.start_owner(shared)
    on_exit(fn -> DataCase.stop_owner(owner, shared) end)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
