defmodule ExOS.Admission.Error do
  @moduledoc """
  Typed admission refusals. Each code has a fixed HTTP status, and only the 503 codes
  are retryable. Refusals never carry journal entries, workload data or the seed.
  `pruned_through` is the last sequence that a journal cut removed.
  """

  defstruct [:code, :field, :scope, :pruned_through]

  @type code ::
          :forwarded_request_invalid
          | :assertion_missing
          | :assertion_malformed
          | :unknown_key
          | :signature_invalid
          | :wrong_audience
          | :assertion_lifetime_invalid
          | :assertion_not_yet_valid
          | :assertion_expired
          | :assertion_replayed
          | :request_mismatch
          | :body_integrity
          | :wrong_target
          | :host_not_routed
          | :scope_missing
          | :unknown_route
          | :activity_gap
          | :keys_unavailable
          | :clock_unreliable
          | :journal_unavailable
          | :reader_key_unavailable
          | :storage_low

  @type t :: %__MODULE__{
          code: code(),
          field: String.t() | nil,
          scope: String.t() | nil,
          pruned_through: pos_integer() | nil
        }

  @table %{
    forwarded_request_invalid:
      {400, "the router did not supply X-Forwarded-Method, X-Forwarded-Host and X-Forwarded-Uri"},
    assertion_missing: {401, "the request carries no exos-assertion header"},
    assertion_malformed: {401, "the exos-assertion header is not a valid exos-assertion/1 value"},
    unknown_key: {401, "no provisioned gateway key matches the assertion"},
    signature_invalid: {401, "the assertion signature does not verify"},
    wrong_audience: {401, "the assertion is addressed to another host"},
    assertion_lifetime_invalid:
      {401, "the assertion lifetime is not between 1 ms and the maximum"},
    assertion_not_yet_valid: {401, "the assertion was issued in the future"},
    assertion_expired: {401, "the assertion deadline has passed"},
    assertion_replayed: {401, "the assertion ID has already been admitted"},
    request_mismatch: {403, "the assertion is bound to a different request"},
    body_integrity: {403, "the request body does not match the signed descriptor"},
    wrong_target: {403, "the assertion names a target this host does not serve"},
    host_not_routed: {403, "the host is not routed by this appliance"},
    scope_missing: {403, "the principal lacks the scope this host requires"},
    unknown_route: {404, "no ExOS context serves this path"},
    activity_gap: {410, "entries after the cursor were removed"},
    keys_unavailable: {503, "gateway signature verification is unavailable"},
    clock_unreliable: {503, "the host clock is behind the journal"},
    journal_unavailable: {503, "the journal cannot be read or written at the moment"},
    reader_key_unavailable: {503, "no reader key is provisioned to seal the request"},
    storage_low: {503, "the host has too little free storage for new work"}
  }

  @doc "Builds a refusal."
  @spec new(code(), keyword()) :: t()
  def new(code, opts \\ []) when is_map_key(@table, code) do
    struct!(%__MODULE__{code: code}, opts)
  end

  @doc "The HTTP status for a refusal."
  @spec status(t()) :: pos_integer()
  def status(%__MODULE__{code: code}), do: @table |> Map.fetch!(code) |> elem(0)

  @doc "Whether a gateway may retry the same request later."
  @spec retryable?(t()) :: boolean()
  def retryable?(error), do: status(error) == 503

  @doc "The JSON body of a refusal."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{code: code} = error) do
    {_, message} = Map.fetch!(@table, code)

    body =
      %{"code" => Atom.to_string(code), "message" => message, "retryable" => retryable?(error)}
      |> put_present("field", error.field)
      |> put_present("scope", error.scope)
      |> put_present("pruned_through", error.pruned_through)

    %{"error" => body}
  end

  @doc "All refusal codes, for tests and documentation."
  @spec codes() :: [code()]
  def codes, do: Map.keys(@table)

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
