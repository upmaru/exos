defmodule ExOS.Web.Router do
  @moduledoc """
  Routes are namespaced by the context that owns them and carry no version prefix.
  The router calls `GET /admission` through `forward_auth` before delivering
  requests to execution intake and status.
  """

  use Phoenix.Router, helpers: false

  scope "/", ExOS.Web do
    # forward_auth carries the upstream client's Accept header. Admission
    # always returns an empty success or a typed JSON refusal.
    get("/admission", AdmissionController, :show)
    post("/executions", ExecutionController, :create)
    get("/executions/:id", ExecutionController, :show)
  end
end
