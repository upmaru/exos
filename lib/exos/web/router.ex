defmodule ExOS.Web.Router do
  @moduledoc """
  Routes are namespaced by the context that owns them and carry no version prefix.
  This slice serves only `GET /admission`, which the router calls through
  `forward_auth`; `/catalog`, `/executions` and the other contexts follow.
  """

  use Phoenix.Router, helpers: false

  scope "/", ExOS.Web do
    # forward_auth carries the upstream client's Accept header. Admission
    # always returns an empty success or a typed JSON refusal.
    get("/admission", AdmissionController, :show)
  end
end
