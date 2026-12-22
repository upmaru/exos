defmodule ExOS.Gateway.Seed do
  @moduledoc """
  The appliance seed: the host identity, its domain and targets, and the public keys
  of the gateways allowed to sign assertions for it.

  The appliance provisioner writes the seed outside the Nix store (Macus for the VZ
  appliance, the enrollment on an Opsmaru host) and systemd passes it to the service as
  a credential. Rotation adds a key ID with an overlapping validity window; removing a
  key ID revokes it at the next load. See the `gateway-assertions` capability.

  An optional `reader` holds the X-Wing public key that journal content is sealed to.
  Its key ID is the SHA-256 of the public key, so two keys can never share an ID.
  """

  alias ExOS.Crypto.XWing
  alias ExOS.Gateway.Seed.Key

  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @domain ~r/\A(?=.{1,253}\z)[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*\z/

  defstruct [:host_id, :domain, :targets, :keys, :reader]

  @type t :: %__MODULE__{
          host_id: String.t(),
          domain: String.t(),
          targets: [String.t()],
          keys: %{{String.t(), String.t()} => Key.t()},
          reader: reader() | nil
        }

  @type reader :: %{key_id: String.t(), public_key: XWing.public_key()}

  defmodule Key do
    @moduledoc "One gateway public key and its optional validity window in Unix milliseconds."
    defstruct [:gateway, :key_id, :public_key, :not_before, :not_after]

    @type t :: %__MODULE__{
            gateway: String.t(),
            key_id: String.t(),
            public_key: <<_::15_616>>,
            not_before: non_neg_integer() | nil,
            not_after: non_neg_integer() | nil
          }

    @doc "Whether the key may verify an assertion issued at `issued_at`."
    @spec valid_at?(t(), integer()) :: boolean()
    def valid_at?(%__MODULE__{not_before: not_before, not_after: not_after}, issued_at) do
      (is_nil(not_before) or issued_at >= not_before) and
        (is_nil(not_after) or issued_at <= not_after)
    end
  end

  @doc "Reads and validates a seed file."
  @spec load(Path.t() | nil) :: {:ok, t()} | {:error, :no_seed | :unreadable | :invalid}
  def load(nil), do: {:error, :no_seed}

  def load(path) do
    with {:ok, binary} <- read(path),
         {:ok, document} <- decode(binary) do
      parse(document)
    end
  end

  @doc "Validates a decoded seed document."
  @spec parse(map()) :: {:ok, t()} | {:error, :invalid}
  def parse(
        %{"version" => 1, "host_id" => host_id, "domain" => domain, "gateways" => gateways} = doc
      )
      when is_list(gateways) do
    targets = Map.get(doc, "targets", [host_id])

    with true <- identifier?(host_id),
         true <- is_binary(domain) and Regex.match?(@domain, domain),
         true <- is_list(targets) and targets != [] and Enum.all?(targets, &identifier?/1),
         {:ok, keys} <- parse_gateways(gateways),
         {:ok, reader} <- parse_reader(doc) do
      {:ok,
       %__MODULE__{
         host_id: host_id,
         domain: domain,
         targets: Enum.uniq(targets),
         keys: keys,
         reader: reader
       }}
    else
      _ -> {:error, :invalid}
    end
  end

  def parse(_), do: {:error, :invalid}

  @doc "Looks up the key for a gateway and key ID."
  @spec key(t(), String.t(), String.t()) :: {:ok, Key.t()} | :error
  def key(%__MODULE__{keys: keys}, gateway, key_id), do: Map.fetch(keys, {gateway, key_id})

  defp read(path) do
    case File.read(path) do
      {:ok, binary} -> {:ok, binary}
      {:error, :enoent} -> {:error, :no_seed}
      {:error, _} -> {:error, :unreadable}
    end
  end

  defp decode(binary) do
    case Jason.decode(binary) do
      {:ok, document} when is_map(document) -> {:ok, document}
      _ -> {:error, :invalid}
    end
  end

  defp parse_gateways(gateways) do
    ids = Enum.map(gateways, &(is_map(&1) && &1["id"]))
    parsed = Enum.map(gateways, &parse_gateway/1)

    if length(ids) == length(Enum.uniq(ids)) and :error not in parsed do
      {:ok, parsed |> Enum.flat_map(fn {:ok, keys} -> keys end) |> Map.new()}
    else
      :error
    end
  end

  defp parse_gateway(%{"id" => id, "keys" => [_ | _] = keys}) do
    if identifier?(id) do
      parsed = Enum.map(keys, &parse_key(id, &1))

      cond do
        Enum.member?(parsed, :error) -> :error
        duplicate_key_ids?(parsed) -> :error
        true -> {:ok, Enum.map(parsed, fn {:ok, key} -> {{id, key.key_id}, key} end)}
      end
    else
      :error
    end
  end

  defp parse_gateway(_), do: :error

  defp parse_key(gateway, %{"key_id" => key_id, "public_key" => public_key} = key) do
    with true <- identifier?(key_id),
         true <- is_binary(public_key) and byte_size(public_key) == 2603,
         {:ok, <<raw::binary-size(1952)>>} <- Base.url_decode64(public_key, padding: false),
         ^public_key <- Base.url_encode64(raw, padding: false),
         {:ok, not_before} <- optional_time(key, "not_before"),
         {:ok, not_after} <- optional_time(key, "not_after"),
         true <- is_nil(not_before) or is_nil(not_after) or not_before <= not_after do
      {:ok,
       %Key{
         gateway: gateway,
         key_id: key_id,
         public_key: raw,
         not_before: not_before,
         not_after: not_after
       }}
    else
      _ -> :error
    end
  end

  defp parse_key(_, _), do: :error

  # Encapsulating once proves that the key is usable before any content needs it.
  defp parse_reader(%{"reader" => %{"alg" => "X-Wing", "public_key" => encoded}})
       when is_binary(encoded) do
    with {:ok, public} <- Base.url_decode64(encoded, padding: false),
         ^encoded <- Base.url_encode64(public, padding: false),
         {:ok, _, _} <- XWing.encapsulate(public) do
      key_id = :crypto.hash(:sha256, public) |> Base.encode16(case: :lower)
      {:ok, %{key_id: key_id, public_key: public}}
    else
      _ -> :error
    end
  end

  defp parse_reader(%{"reader" => _}), do: :error
  defp parse_reader(_), do: {:ok, nil}

  defp optional_time(map, field) do
    case Map.fetch(map, field) do
      :error -> {:ok, nil}
      {:ok, value} when is_integer(value) and value >= 0 -> {:ok, value}
      _ -> :error
    end
  end

  defp duplicate_key_ids?(parsed) do
    ids = Enum.map(parsed, fn {:ok, key} -> key.key_id end)
    length(ids) != length(Enum.uniq(ids))
  end

  defp identifier?(value), do: is_binary(value) and Regex.match?(@identifier, value)
end
