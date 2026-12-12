defmodule ExOS.Web.Endpoint do
  @moduledoc """
  The private gateway API: REST controllers and Phoenix Channels on one endpoint, with
  no HTML, assets, sessions or MCP. In production it listens only on the Unix socket
  that runtime configuration names (default `/run/exos/http.sock`), which the router
  and, on the Macus VZ appliance, the guest bridge reach.
  """

  use Phoenix.Endpoint, otp_app: :exos

  alias ExOS.Web.{AdmissionController, Receiver}

  socket("/socket", ExOS.Web.GatewaySocket, websocket: true, longpoll: false)

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])

  plug(Receiver)

  plug(Plug.Parsers,
    parsers: [:json],
    body_reader: {Receiver, :read_body, []},
    pass: ["application/json"],
    json_decoder: Phoenix.json_library(),
    length: 4_194_304
  )

  plug(ExOS.Web.Router)

  # Phoenix dispatches socket upgrades before endpoint plugs. Verify the
  # delivery here and pass the result under an atom key that query parameters
  # (always strings) cannot supply.
  @impl Plug
  def call(%{path_info: ["socket", "websocket"], method: "GET"} = conn, opts) do
    case Receiver.upgrade(conn) do
      {:ok, assertion} ->
        conn = fetch_query_params(conn)
        super(%{conn | params: Map.put(conn.params, :upgrade, assertion)}, opts)

      {:error, error} ->
        AdmissionController.refused(conn, error)
    end
  end

  def call(conn, opts), do: super(conn, opts)
end
