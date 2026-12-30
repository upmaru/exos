defmodule ExOS.IncusAccess.Lists do
  @moduledoc "An authority with a fresh key, and access lists that it signs."

  alias ExOS.Gateway.Seed.Key
  alias ExOS.IncusAccess.{AccessList, Authority}
  alias Teals.MLDSA65

  @start "9f2c61d04b7e8a35c1d2e3f405162738"
  @now 1_800_000_000_000

  def start, do: @start
  def now, do: @now

  @doc "The private key, and the authority that has its public half."
  def authority(window \\ []) do
    {private, key} = key("k1", window)
    {private, %Authority{gateway: "macus", host_id: "exos-vz-1", keys: [key]}}
  end

  def key(id, window \\ []) do
    {:ok, private, _der} = MLDSA65.generate_key()
    {:ok, public} = MLDSA65.public_key(private)
    {private, struct!(%Key{gateway: "macus", key_id: id, public_key: public}, window)}
  end

  @doc "The claims of a good list, with changes."
  def claims(changes \\ %{}) do
    Map.merge(
      %{
        "format" => "exos-incus-access/1",
        "generation" => 1,
        "issued_at" => @now,
        "issuer" => "macus",
        "projects" => ["agents"],
        "revision" => 12,
        "revoked" => [],
        "start" => @start,
        "target" => "exos-vz-1"
      },
      changes
    )
  end

  def signed(private, changes \\ %{}), do: AccessList.sign(claims(changes), private)

  @doc "A list with these changes that has passed every check."
  def accepted(changes \\ %{}) do
    {private, authority} = authority()
    start = Map.get(changes, "start", @start)
    {:ok, list} = AccessList.accept(signed(private, changes), authority, start, nil, @now)
    list
  end

  @doc "Signs any bytes under any prefix, for what is not a list."
  def signed_bytes(private, domain, payload) do
    {:ok, signature} = MLDSA65.sign(private, domain <> <<0>> <> payload)
    AccessList.encode(payload, signature)
  end

  @doc "A private key as bytes, as hex, as a list of numbers, and each line of its file."
  def secrets(pem) do
    [{_, der, _}] = :public_key.pem_decode(pem)
    raw = elem(:public_key.der_decode(:ECPrivateKey, der), 2)
    lines = pem |> String.split("\n") |> Enum.filter(&(byte_size(&1) == 64))
    numbers = raw |> :binary.bin_to_list() |> inspect(limit: :infinity) |> String.slice(1..60)
    [raw, Base.encode16(raw), Base.encode16(raw, case: :lower), numbers | lines]
  end
end
