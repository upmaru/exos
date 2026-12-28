defmodule ExOS.Web.Router do
  @moduledoc """
  Routes are namespaced by the context that owns them and carry no version prefix.
  The router calls `GET /admission` through `forward_auth` before delivering
  requests to catalog discovery, execution intake, decisions and status.
  """

  use Phoenix.Router, helpers: false

  alias ExOS.Policy.Store
  alias ExOS.Web.ErrorJSON

  # Only matched context routes may consume a delivery or decode a body.
  # Unknown routes, including MCP requests, never enter the parser.
  pipeline :delivery do
    plug(ExOS.Web.Receiver)
    plug(ExOS.Web.Body)
  end

  # Without a policy mode these routes do not exist, so they consume no delivery.
  pipeline :policy do
    plug(:policy_configured)
  end

  scope "/", ExOS.Web do
    # forward_auth carries the upstream client's Accept header. Admission
    # always returns an empty success or a typed JSON refusal.
    get("/admission", AdmissionController, :show)
  end

  scope "/", ExOS.Web do
    pipe_through(:delivery)

    get("/journal", JournalController, :index)
    get("/journal/checkpoint", JournalController, :checkpoint)
    get("/journal/:sequence/content", JournalController, :content)
    get("/catalog", CatalogController, :index)
    post("/catalog/search", CatalogController, :search)
    get("/executions", ExecutionController, :index)
    post("/executions", ExecutionController, :create)
    get("/executions/:id", ExecutionController, :show)
    get("/executions/:id/events", ExecutionController, :events)
    post("/executions/:id/approvals", ExecutionController, :decide)
    get("/activity", ExecutionController, :activity)
  end

  scope "/", ExOS.Web do
    pipe_through([:policy, :delivery])

    get("/policy", PolicyController, :show)
    put("/policy/owner-grants", PolicyController, :replace)
  end

  defp policy_configured(conn, _) do
    if Store.configured?() do
      conn
    else
      conn
      |> Plug.Conn.put_status(404)
      |> Phoenix.Controller.json(ErrorJSON.render("404.json", %{}))
      |> Plug.Conn.halt()
    end
  end
end
