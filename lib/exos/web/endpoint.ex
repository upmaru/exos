defmodule ExOS.Web.Endpoint do
  @moduledoc """
  The private gateway API: REST controllers and Phoenix Channels on one endpoint, with
  no HTML, assets, sessions or MCP. In production it listens only on the Unix socket
  that runtime configuration names (default `/run/exos/http.sock`), which the router
  and, on the Macus VZ appliance, the guest bridge reach.
  """

  use Phoenix.Endpoint, otp_app: :exos

  socket("/socket", ExOS.Web.GatewaySocket, websocket: true, longpoll: false)

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Phoenix.json_library(),
    length: 4_194_304
  )

  plug(ExOS.Web.Router)
end
