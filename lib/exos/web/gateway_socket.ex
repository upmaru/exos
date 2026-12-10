defmodule ExOS.Web.GatewaySocket do
  @moduledoc """
  The Phoenix Channels socket for gateways.

  Channel joins carry an `exos-assertion/1` value with method `JOIN` (see the
  `gateway-assertions` capability). Until join verification and the first topics
  (`executions:{id}`, `activity:{target}`, `workloads:{target}`) land, every connection
  is refused.
  """

  use Phoenix.Socket

  # TODO(define-gateway-assertions task 5.3): verify join assertions and add topics.
  @impl true
  def connect(_params, _socket, _connect_info), do: {:error, :unauthorized}

  @impl true
  def id(_socket), do: nil
end
