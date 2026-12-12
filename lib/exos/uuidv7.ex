defmodule ExOS.UUIDv7 do
  @moduledoc """
  RFC 9562 version 7 UUIDs as an Ecto type, the primary key of every exOS table except
  `journal_entries` and `assertion_uses` (see `ExOS.Schema`).

  A UUIDv7 is a 48-bit Unix millisecond timestamp, the version (7), 12 random bits,
  the RFC variant (`0b10`) and 62 more random bits from `:crypto.strong_rand_bytes/1`.
  IDs generated in later milliseconds sort after earlier ones, so SQLite index inserts
  stay append-mostly; IDs from the same millisecond are in random order.

  Values are the canonical lowercase, hyphenated 36-character string, stored as TEXT.
  Casting accepts upper case and normalizes it, and refuses anything that is not a
  version 7 UUID with the RFC variant.

  The Ecto type is `:string`, not `:binary_id`: Ecto hands `:binary_id` primary keys
  to the adapter, and ecto_sqlite3 would generate version 4 UUIDs.
  """

  use Ecto.Type

  @typedoc "A canonical lowercase UUIDv7 string."
  @type t :: <<_::288>>

  @version 7
  @variant 0b10
  @max_unix_ms 0xFFFFFFFFFFFF

  @impl true
  def type, do: :string

  @impl true
  def cast(value) when is_binary(value), do: parse(value)
  def cast(_), do: :error

  @impl true
  def load(value) when is_binary(value), do: parse(value)
  def load(_), do: :error

  @impl true
  def dump(value) when is_binary(value), do: parse(value)
  def dump(_), do: :error

  @impl true
  def autogenerate, do: generate()

  @doc "Generates a UUIDv7 for the current time."
  @spec generate() :: t()
  def generate, do: generate(System.system_time(:millisecond))

  @doc "Generates a UUIDv7 for `unix_ms`, a Unix time in milliseconds."
  @spec generate(non_neg_integer()) :: t()
  def generate(unix_ms) when is_integer(unix_ms) and unix_ms in 0..@max_unix_ms//1 do
    <<rand_a::12, _::6, rand_b::62>> = :crypto.strong_rand_bytes(10)
    encode(<<unix_ms::48, @version::4, rand_a::12, @variant::2, rand_b::62>>)
  end

  @doc "The Unix millisecond timestamp of a UUIDv7."
  @spec timestamp(t()) :: {:ok, non_neg_integer()} | :error
  def timestamp(value) do
    with {:ok, canonical} <- parse(value) do
      <<unix_ms::48, _::80>> = decode!(canonical)
      {:ok, unix_ms}
    end
  end

  defp parse(value) do
    canonical = String.downcase(value)

    case canonical |> String.split("-") |> Enum.map(&byte_size/1) do
      [8, 4, 4, 4, 12] -> version_7(canonical)
      _ -> :error
    end
  end

  # Base.decode16/2 refuses anything that is not lowercase hex.
  defp version_7(canonical) do
    case Base.decode16(String.replace(canonical, "-", ""), case: :lower) do
      {:ok, <<_::48, @version::4, _::12, @variant::2, _::62>>} -> {:ok, canonical}
      _ -> :error
    end
  end

  defp decode!(canonical),
    do: canonical |> String.replace("-", "") |> Base.decode16!(case: :lower)

  defp encode(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>) do
    [a, b, c, d, e] |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end
end
