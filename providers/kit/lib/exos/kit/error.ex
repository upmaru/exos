defmodule ExOS.Kit.Error do
  @moduledoc """
  The typed errors of `exos-provider/1`: `{"error": {"kind", "message", ...}}`.

  An error means that the request submitted nothing, except `outcome_unknown`. Work
  that may have reached the backend is answered with a receipt.
  """
  alias ExOS.Kit
  alias Plug.Conn.Status

  @errors %{
    unsupported_protocol: {400, "the protocol version is not supported"},
    invalid_request_id: {400, "a request ID is required"},
    missing_deadline: {400, "a deadline is required"},
    invalid_deadline: {400, "the deadline is not a time this provider accepts"},
    deadline_exceeded: {504, "the deadline passed"},
    missing_plan_digest: {400, "the admitted plan digest is required"},
    invalid_request: {400, "the request is malformed"},
    peer_refused: {403, "this local user may not connect"},
    not_found: {404, "there is no such resource"},
    unknown_operation: {404, "the provider does not have this operation"},
    unsupported_contract: {409, "the provider does not have this contract version"},
    plan_required: {409, "the operation is not read-only and needs a plan"},
    read_only_operation: {409, "the operation is read-only and has no plan"},
    binding_mismatch: {409, "the request names another provider, target or generation"},
    guard_mismatch: {409, "the replay guard changed after this step was admitted"},
    plan_not_admitted: {409, "the plan is not the admitted plan"},
    receipt_conflict: {409, "this step was already claimed with other content"},
    body_too_large: {413, "the request is too large"},
    invalid_input: {422, "the input does not match the operation's contract"},
    plan_refused: {422, "the provider could not prepare a plan"},
    read_refused: {422, "the provider refused the read"},
    usage_refused: {422, "the provider could not say what its namespaces use"},
    result_too_large: {422, "the result is larger than the operation declares"},
    busy: {503, "the provider runs as much work as it may"},
    guard_unavailable: {503, "the replay guard cannot record a receipt"},
    outcome_unknown: {500, "the submission may have started, and its receipt cannot be read"},
    provider_failed: {500, "the provider failed before it submitted anything"}
  }

  @type kind :: atom()

  @doc "The HTTP status and body of an error."
  @spec render(kind(), map()) :: {pos_integer(), map()}
  def render(kind, details \\ %{}) do
    {status, message} = Map.fetch!(@errors, kind)

    {status,
     %{"error" => Map.merge(details, %{"kind" => Atom.to_string(kind), "message" => message})}}
  end

  @doc "A complete HTTP response, for a connection that never reaches the HTTP server."
  @spec raw_response(kind()) :: iodata()
  def raw_response(kind) do
    {status, body} = render(kind)
    body = Jason.encode!(body)

    [
      "HTTP/1.1 #{status} #{Status.reason_phrase(status)}\r\n",
      "exos-protocol: #{Kit.protocol()}\r\ncontent-type: application/json\r\n",
      "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
      body
    ]
  end
end
