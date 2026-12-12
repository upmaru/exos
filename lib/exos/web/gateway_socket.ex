defmodule ExOS.Web.GatewaySocket do
  @moduledoc """
  The Phoenix Channels socket for gateways.

  The endpoint verifies the router delivery before the upgrade. Each channel
  then admits a fresh assertion bound to the socket identity and its topic.
  """

  use Phoenix.Socket, log: false

  alias ExOS.Web.GatewayChannel

  channel("activity:*", GatewayChannel)
  channel("executions:*", GatewayChannel)
  channel("workloads:*", GatewayChannel)

  @impl true
  def connect(%{upgrade: %ExOS.Assertion{} = upgrade}, socket, _connect_info),
    do: {:ok, assign(socket, :upgrade, upgrade)}

  def connect(_params, _socket, _connect_info), do: {:error, :unauthorized}

  @impl true
  def id(_socket), do: nil
end
