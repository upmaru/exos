defmodule ExOS.Web.Router do
  @moduledoc """
  Routes are namespaced by the context that owns them and carry no version prefix.
  The router calls `GET /admission` through `forward_auth` before delivering
  requests to catalog discovery, execution intake and status.
  """

  use Phoenix.Router, helpers: false

  # Only matched context routes may consume a delivery or decode a body.
  # Unknown routes, including MCP requests, never enter the parser.
  pipeline :delivery do
    plug(ExOS.Web.Receiver)
    plug(ExOS.Web.Body)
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
    post("/executions", ExecutionController, :create)
    get("/executions/:id", ExecutionController, :show)
  end
end
