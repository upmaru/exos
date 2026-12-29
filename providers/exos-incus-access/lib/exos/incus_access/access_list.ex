defmodule ExOS.IncusAccess.AccessList do
  @moduledoc """
  `exos-incus-access/1`: the signed list of the projects that ExOS may use in Incus.

      v1.<base64url(payload)>.<base64url(signature)>
      signature = ML-DSA-65(authority key, "exos-incus-access/1" <> <<0>> <> payload)

  The payload is canonical JSON, and base64url has no padding, as in a gateway assertion.

  | Field | Value |
  | --- | --- |
  | `format` | `exos-incus-access/1` |
  | `issuer`, `target` | The gateway that signed it, and the host ID of the seed |
  | `issued_at` | Unix time in milliseconds, only for the log |
  | `start` | The value that the program made at this start of the machine |
  | `revision` | From 1. Rises with each change of the next three fields |
  | `generation` | From 1. A higher one asks for a new certificate |
  | `projects` | At most 64 names, each once, in any order |
  | `revoked` | At most 64 SHA-256 fingerprints in lowercase hex, each once, in any order |

  Every field is required and no other one is allowed. So an old program never overlooks a
  limit that a later format adds.

  `accept/5` is the only way to a list that may be used. It changes nothing itself.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.Authority
  alias Teals.MLDSA65

  @format "exos-incus-access/1"
  @domain @format <> <<0>>
  # The longest valid list has less than 33,000 bytes.
  @max_bytes 65_536
  @max_items 64

  @fields ~w(format generation issued_at issuer projects revision revoked start target)
  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @project ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @fingerprint ~r/\A[0-9a-f]{64}\z/
  @start ~r/\A[0-9a-f]{32}\z/

  @enforce_keys [:issuer, :target, :issued_at, :start, :revision, :generation] ++
                  [:projects, :revoked, :content]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          issuer: String.t(),
          target: String.t(),
          issued_at: non_neg_integer(),
          start: String.t(),
          revision: pos_integer(),
          generation: pos_integer(),
          projects: [String.t()],
          revoked: [String.t()],
          content: String.t()
        }

  @typedoc """
  What is kept of the highest list so far. `content` is a digest of what may not change
  while the revision stays: the generation, the projects and the revoked fingerprints.
  """
  @type seen :: %{revision: pos_integer(), generation: pos_integer(), content: String.t()}

  @type refusal ::
          :list_malformed
          | :format_unsupported
          | :signature_invalid
          | :verification_unavailable
          | :wrong_issuer
          | :wrong_target
          | :wrong_start
          | :old_generation
          | :old_revision
          | :revision_conflict

  @doc """
  Checks a list as it arrived. `start` is the value of this start of the machine, `seen`
  the highest list so far or nil, and `now` the time in milliseconds.
  """
  @spec accept(binary(), Authority.t(), String.t(), seen() | nil, integer()) ::
          {:ok, t()} | {:error, refusal()}
  def accept(text, %Authority{} = authority, start, seen, now) do
    with {:ok, payload, signature} <- decode(text),
         {:ok, claims} <- claims(payload),
         :ok <- verify(payload, signature, Authority.keys_at(authority, now)),
         list = from_claims(claims),
         :ok <- check(list.issuer == authority.gateway, :wrong_issuer),
         :ok <- check(list.target == authority.host_id, :wrong_target),
         :ok <- check(list.start == start, :wrong_start),
         :ok <- newer(list, seen),
         do: {:ok, list}
  end

  @doc "What to keep of an accepted list for the next call of `accept/5`."
  @spec seen(t()) :: seen()
  def seen(%__MODULE__{} = list), do: Map.take(list, [:revision, :generation, :content])

  @doc "Signs claims. A host does the same. ExOS uses this only for tests."
  @spec sign(map(), MLDSA65.signing_key()) :: String.t()
  def sign(claims, key) do
    payload = CanonicalJSON.encode!(claims)
    {:ok, signature} = MLDSA65.sign(key, @domain <> payload)
    encode(payload, signature)
  end

  @doc false
  def encode(payload, signature),
    do:
      Enum.join(
        ["v1" | Enum.map([payload, signature], &Base.url_encode64(&1, padding: false))],
        "."
      )

  defp decode(text) when is_binary(text) and byte_size(text) <= @max_bytes do
    with ["v1", payload, signature] <- String.split(text, ".", parts: 4),
         {:ok, payload} <- decode_part(payload),
         {:ok, <<signature::binary-size(3309)>>} <- decode_part(signature) do
      {:ok, payload, signature}
    else
      _ -> {:error, :list_malformed}
    end
  end

  defp decode(_), do: {:error, :list_malformed}

  # Unused bits at the end would give the same bytes a second spelling.
  defp decode_part(text) do
    with {:ok, bytes} <- Base.url_decode64(text, padding: false),
         ^text <- Base.url_encode64(bytes, padding: false),
         do: {:ok, bytes}
  end

  defp claims(payload) do
    case CanonicalJSON.decode_canonical(payload) do
      {:ok, %{"format" => @format} = claims} ->
        with :ok <- check(valid?(claims), :list_malformed), do: {:ok, claims}

      # A later format of this list. A request or a policy is none.
      {:ok, %{"format" => "exos-incus-access/" <> _}} ->
        {:error, :format_unsupported}

      _ ->
        {:error, :list_malformed}
    end
  end

  defp valid?(claims) do
    Enum.sort(Map.keys(claims)) == @fields and
      matches?(claims["issuer"], @identifier) and
      matches?(claims["target"], @identifier) and
      matches?(claims["start"], @start) and
      number?(claims["issued_at"], 0) and
      number?(claims["revision"], 1) and
      number?(claims["generation"], 1) and
      items?(claims["projects"], @project) and
      items?(claims["revoked"], @fingerprint)
  end

  defp matches?(value, pattern), do: is_binary(value) and Regex.match?(pattern, value)
  defp number?(value, least), do: is_integer(value) and value >= least

  defp items?(items, pattern) do
    is_list(items) and length(items) <= @max_items and Enum.all?(items, &matches?(&1, pattern)) and
      Enum.uniq(items) == items
  end

  # The list does not say which key signed it. While a key is replaced there are two.
  defp verify(payload, signature, keys) do
    results = Enum.map(keys, &MLDSA65.verify(&1, @domain <> payload, signature))

    cond do
      :ok in results -> :ok
      {:error, :unavailable} in results -> {:error, :verification_unavailable}
      true -> {:error, :signature_invalid}
    end
  end

  defp from_claims(claims) do
    [projects, revoked] = for name <- ~w(projects revoked), do: Enum.sort(claims[name])

    content =
      CanonicalJSON.encode!(%{
        "generation" => claims["generation"],
        "projects" => projects,
        "revoked" => revoked
      })

    %__MODULE__{
      issuer: claims["issuer"],
      target: claims["target"],
      issued_at: claims["issued_at"],
      start: claims["start"],
      revision: claims["revision"],
      generation: claims["generation"],
      projects: projects,
      revoked: revoked,
      content: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)
    }
  end

  defp newer(_, nil), do: :ok

  defp newer(list, seen) do
    cond do
      list.generation < seen.generation -> {:error, :old_generation}
      list.revision < seen.revision -> {:error, :old_revision}
      list.revision > seen.revision or list.content == seen.content -> :ok
      true -> {:error, :revision_conflict}
    end
  end

  defp check(true, _), do: :ok
  defp check(false, reason), do: {:error, reason}
end
