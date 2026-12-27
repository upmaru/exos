defmodule ExOS.Assertion do
  @moduledoc """
  `exos-assertion/1`: the gateway-signed statement attached to every forwarded request.

      exos-assertion: v1.<base64url(payload)>.<base64url(signature)>
      signature = ML-DSA-65(gateway key, "exos-assertion/1" <> <<0>> <> payload)

  The payload is canonical JSON (see `ExOS.CanonicalJSON`). The signature covers the
  exact bytes received, and the payload must also round-trip to the same bytes, so an
  assertion has one encoding. The `gateway-assertions` capability is the normative
  definition.

  `sha256` identifies the assertion. It covers the complete header value, signature
  included. The journal keeps it next to most of the claims and leaves some of them out on
  purpose. A digest of the payload alone would let a reader of the journal confirm a guess
  at what is missing. Nobody can guess the signature, and ExOS does not store it.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Gateway.Seed
  alias Teals.MLDSA65

  @prefix "v1."
  @domain "exos-assertion/1" <> <<0>>
  @body_domain "exos-body/1" <> <<0>>
  @max_header_bytes 20_480
  @max_inline_body 4_194_304
  @max_scopes 64
  @max_path_bytes 8192

  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @assertion_id ~r/\A[A-Za-z0-9_-]{16,128}\z/
  @principal ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/
  @scope ~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\z/
  @method ~r/\A[A-Z][A-Z0-9_-]{0,31}\z/
  @host ~r/\A[a-z0-9.-]{1,253}(:[0-9]{1,5})?\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/

  @required ~w(gateway key_id id audience issued_at deadline principal scopes target method host path headers_sha256 body)
  @optional ~w(tls_client_sha256 api_version generation)

  defstruct [
    :gateway,
    :key_id,
    :id,
    :audience,
    :issued_at,
    :deadline,
    :principal,
    :scopes,
    :target,
    :method,
    :host,
    :path,
    :headers_sha256,
    :body,
    :tls_client_sha256,
    :api_version,
    :generation,
    :sha256
  ]

  @type body :: %{length: non_neg_integer(), sha256: String.t()} | :streamed

  @type t :: %__MODULE__{
          gateway: String.t(),
          key_id: String.t(),
          id: String.t(),
          audience: String.t(),
          issued_at: non_neg_integer(),
          deadline: non_neg_integer(),
          principal: String.t(),
          scopes: [String.t()],
          target: String.t(),
          method: String.t(),
          host: String.t(),
          path: String.t(),
          headers_sha256: String.t(),
          body: body(),
          tls_client_sha256: String.t() | nil,
          api_version: String.t() | nil,
          generation: non_neg_integer() | nil,
          sha256: String.t()
        }

  @typedoc "A decoded assertion whose signature has not been checked yet."
  @type unverified :: %{assertion: t(), payload: binary(), signature: binary()}

  @doc "The SHA-256 of an empty body or an empty header set, in lowercase hex."
  @spec empty_sha256() :: String.t()
  def empty_sha256, do: sha256_hex("")

  @doc """
  Parses a header value into an unverified assertion. Every syntactic failure is
  `:assertion_malformed`; nothing about the payload is trusted until `verify/2`.
  """
  @spec decode(String.t() | nil) ::
          {:ok, unverified()} | {:error, :assertion_missing | :assertion_malformed}
  def decode(nil), do: {:error, :assertion_missing}

  def decode(value) when is_binary(value) and byte_size(value) <= @max_header_bytes do
    with @prefix <> rest <- value,
         [encoded_payload, encoded_signature] <- String.split(rest, ".", parts: 3),
         {:ok, payload} <- decode_part(encoded_payload),
         {:ok, signature} when byte_size(signature) in [3309, 64] <-
           decode_part(encoded_signature),
         {:ok, claims} when is_map(claims) <- CanonicalJSON.decode_canonical(payload),
         {:ok, assertion} <- from_claims(claims) do
      {:ok,
       %{
         assertion: %{assertion | sha256: sha256_hex(value)},
         payload: payload,
         signature: signature
       }}
    else
      _ -> {:error, :assertion_malformed}
    end
  end

  def decode(_), do: {:error, :assertion_malformed}

  defp decode_part(encoded) do
    with {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         ^encoded <- Base.url_encode64(bytes, padding: false) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  @doc """
  Verifies the signature with the seed's key for the assertion's gateway and key ID.
  The key must be valid at the assertion's `issued_at`.
  """
  @spec verify(unverified(), Seed.t()) ::
          {:ok, t()} | {:error, :unknown_key | :signature_invalid | :keys_unavailable}
  def verify(%{assertion: assertion, payload: payload, signature: signature}, %Seed{} = seed) do
    with {:ok, key} <- Seed.key(seed, assertion.gateway, assertion.key_id),
         true <- Seed.Key.valid_at?(key, assertion.issued_at) do
      # A legacy 64-byte signature must produce signature_invalid after key
      # lookup. Only ML-DSA-65 is ever used to verify an assertion.
      case MLDSA65.verify(key.public_key, @domain <> payload, signature) do
        :ok -> {:ok, assertion}
        {:error, :unavailable} -> {:error, :keys_unavailable}
        {:error, _} -> {:error, :signature_invalid}
      end
    else
      _ -> {:error, :unknown_key}
    end
  end

  @doc """
  Encodes and signs claims into a header value. Gateways implement the same steps; ExOS
  uses this for tests and shared test vectors.
  """
  @spec sign(map(), MLDSA65.signing_key()) :: String.t()
  def sign(claims, private_key) when is_map(claims) do
    payload = CanonicalJSON.encode!(claims)
    {:ok, signature} = MLDSA65.sign(private_key, @domain <> payload)

    @prefix <>
      Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(signature, padding: false)
  end

  @doc """
  The message a gateway signs for the streamed-body trailer `exos-body-signature`.
  Receivers verify it with the assertion's key before committing a staged body.
  """
  @spec body_trailer_message(String.t(), non_neg_integer(), String.t()) :: binary()
  def body_trailer_message(assertion_id, length, sha256) do
    @body_domain <> assertion_id <> <<0>> <> Integer.to_string(length) <> <<0>> <> sha256
  end

  @doc "The maximum inline body length in bytes. Larger bodies are streamed with a trailer."
  @spec max_inline_body() :: pos_integer()
  def max_inline_body, do: @max_inline_body

  defp from_claims(claims) do
    keys = Map.keys(claims)

    with true <- Enum.all?(@required, &Map.has_key?(claims, &1)),
         true <- Enum.all?(keys, &(&1 in @required or &1 in @optional)),
         {:ok, body} <- body(claims["body"]),
         true <- valid_claims?(claims) do
      {:ok,
       %__MODULE__{
         gateway: claims["gateway"],
         key_id: claims["key_id"],
         id: claims["id"],
         audience: claims["audience"],
         issued_at: claims["issued_at"],
         deadline: claims["deadline"],
         principal: claims["principal"],
         scopes: claims["scopes"],
         target: claims["target"],
         method: claims["method"],
         host: claims["host"],
         path: claims["path"],
         headers_sha256: claims["headers_sha256"],
         body: body,
         tls_client_sha256: claims["tls_client_sha256"],
         api_version: claims["api_version"],
         generation: claims["generation"]
       }}
    else
      _ -> :error
    end
  end

  defp valid_claims?(claims) do
    checks = [
      {"gateway", &identifier?/1},
      {"key_id", &identifier?/1},
      {"id", &matches?(&1, @assertion_id)},
      {"audience", &identifier?/1},
      {"issued_at", &time?/1},
      {"deadline", &time?/1},
      {"principal", &matches?(&1, @principal)},
      {"scopes", &scopes?/1},
      {"target", &identifier?/1},
      {"method", &matches?(&1, @method)},
      {"host", &matches?(&1, @host)},
      {"path", &path?/1},
      {"headers_sha256", &matches?(&1, @hex64)},
      {"tls_client_sha256", &matches?(&1, @hex64)},
      {"api_version", &identifier?/1},
      {"generation", &time?/1}
    ]

    # Required fields are known to be present; optional ones are checked only when sent.
    Enum.all?(checks, fn {field, check} ->
      case Map.fetch(claims, field) do
        {:ok, value} -> check.(value)
        :error -> true
      end
    end)
  end

  defp body(%{"length" => length, "sha256" => sha256} = body)
       when map_size(body) == 2 and is_integer(length) and length >= 0 and
              length <= @max_inline_body do
    if matches?(sha256, @hex64), do: {:ok, %{length: length, sha256: sha256}}, else: :error
  end

  defp body(%{"streamed" => true} = body) when map_size(body) == 1, do: {:ok, :streamed}
  defp body(_), do: :error

  defp scopes?(scopes) when is_list(scopes) and length(scopes) <= @max_scopes do
    Enum.all?(scopes, &matches?(&1, @scope)) and scopes == scopes |> Enum.uniq() |> Enum.sort()
  end

  defp scopes?(_), do: false

  defp path?(path) do
    is_binary(path) and byte_size(path) <= @max_path_bytes and String.starts_with?(path, "/") and
      not String.contains?(path, ["\s", "\t", "\r", "\n", <<0>>])
  end

  defp identifier?(value), do: matches?(value, @identifier)
  defp time?(value), do: is_integer(value) and value >= 0
  defp matches?(value, regex), do: is_binary(value) and Regex.match?(regex, value)

  defp sha256_hex(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
