defmodule ExOS.Web.Router do
  @moduledoc """
  Routes are namespaced by the context that owns them and carry no version prefix.
  This slice serves only `GET /admission`, which the router calls through
  `forward_auth`; `/catalog`, `/executions` and the other contexts follow.
  """

  use Phoenix.Router, helpers: false

  pipeline :gateway do
    plug(:accepts, ["json"])
  end

  scope "/", ExOS.Web do
    pipe_through(:gateway)

    get("/admission", AdmissionController, :show)
  end
end
