defmodule ExOS.CanonicalJSON do
  @moduledoc """
  Canonical JSON for assertions and journal hashes: the subset of RFC 8785 (JSON
  Canonicalization Scheme) without floating-point numbers.

  Object keys are sorted by UTF-16 code units, as RFC 8785 requires (byte order for
  ASCII keys), there is no insignificant whitespace, integers are written in decimal
  within the interoperable range of ±(2^53 − 1), and strings escape only `"`, `\\`
  and U+0000–U+001F. One value has exactly one encoding, so a verifier can refuse any
  other spelling by re-encoding what it decoded.
  """

  @max_integer 9_007_199_254_740_991

  @typedoc "A value this encoder accepts: maps with string or atom keys, lists, strings, integers, booleans and nil."
  @type value ::
          %{optional(String.t() | atom()) => value()}
          | [value()]
          | String.t()
          | integer()
          | boolean()
          | nil

  @doc "Encodes a value canonically. Floats, out-of-range integers and invalid UTF-8 are refused."
  @spec encode(value()) :: {:ok, binary()} | {:error, :not_canonical}
  def encode(value) do
    {:ok, value |> do_encode() |> IO.iodata_to_binary()}
  catch
    :not_canonical -> {:error, :not_canonical}
  end

  @doc "Like `encode/1`, but raises for values outside the canonical subset."
  @spec encode!(value()) :: binary()
  def encode!(value) do
    case encode(value) do
      {:ok, binary} -> binary
      {:error, :not_canonical} -> raise ArgumentError, "value has no canonical JSON encoding"
    end
  end

  @doc """
  Decodes `binary` and returns the value only if `binary` is already its canonical
  encoding. Duplicate keys, whitespace, alternative number forms and unnecessary
  escapes all fail the round trip.
  """
  @spec decode_canonical(binary()) :: {:ok, value()} | {:error, :not_canonical}
  def decode_canonical(binary) when is_binary(binary) do
    with {:ok, value} <- Jason.decode(binary),
         {:ok, ^binary} <- encode(value) do
      {:ok, value}
    else
      _ -> {:error, :not_canonical}
    end
  end

  defp do_encode(nil), do: "null"
  defp do_encode(true), do: "true"
  defp do_encode(false), do: "false"

  defp do_encode(integer) when is_integer(integer) and abs(integer) <= @max_integer,
    do: Integer.to_string(integer)

  defp do_encode(binary) when is_binary(binary) do
    if String.valid?(binary), do: [?", escape(binary, []), ?"], else: throw(:not_canonical)
  end

  defp do_encode(list) when is_list(list) do
    [?[, list |> Enum.map(&do_encode/1) |> Enum.intersperse(?,), ?]]
  end

  defp do_encode(map) when is_map(map) and not is_struct(map) do
    members =
      map
      |> Enum.map(fn {key, value} -> {key(key), value} end)
      |> Enum.sort_by(fn {key, _} -> :unicode.characters_to_binary(key, :utf8, :utf16) end)
      |> dedupe_keys()
      |> Enum.map(fn {key, value} -> [do_encode(key), ?:, do_encode(value)] end)

    [?{, Enum.intersperse(members, ?,), ?}]
  end

  defp do_encode(_), do: throw(:not_canonical)

  defp key(key) when is_binary(key), do: key

  defp key(key) when is_atom(key) and not is_boolean(key) and not is_nil(key),
    do: Atom.to_string(key)

  defp key(_), do: throw(:not_canonical)

  # A map with both :name and "name" would otherwise encode a duplicate key.
  defp dedupe_keys(sorted) do
    sorted
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.each(fn [{a, _}, {b, _}] -> if a == b, do: throw(:not_canonical) end)

    sorted
  end

  defp escape(<<>>, acc), do: acc |> Enum.reverse()
  defp escape(<<?", rest::binary>>, acc), do: escape(rest, ["\\\"" | acc])
  defp escape(<<?\\, rest::binary>>, acc), do: escape(rest, ["\\\\" | acc])
  defp escape(<<?\b, rest::binary>>, acc), do: escape(rest, ["\\b" | acc])
  defp escape(<<?\t, rest::binary>>, acc), do: escape(rest, ["\\t" | acc])
  defp escape(<<?\n, rest::binary>>, acc), do: escape(rest, ["\\n" | acc])
  defp escape(<<?\f, rest::binary>>, acc), do: escape(rest, ["\\f" | acc])
  defp escape(<<?\r, rest::binary>>, acc), do: escape(rest, ["\\r" | acc])

  defp escape(<<byte, rest::binary>>, acc) when byte < 0x20 do
    hex = byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")
    escape(rest, ["\\u" <> hex | acc])
  end

  defp escape(<<byte, rest::binary>>, acc), do: escape(rest, [byte | acc])
end
