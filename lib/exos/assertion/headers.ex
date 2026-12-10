defmodule ExOS.Assertion.Headers do
  @moduledoc """
  The digest of the security-relevant headers that an assertion binds.

  Covered: the exact names below and every name starting with `x-incus-` or
  `x-docker-`. Framing (`content-length`, `transfer-encoding`), credentials, cookies,
  `exos-*` and `x-forwarded-*` are not covered; the body binding and the router own
  those. Canonical form: lowercase names, each name's values trimmed and joined with
  `,` in received order, one `name:value\\n` line per name sorted by name, SHA-256 in
  lowercase hex.
  """

  @covered ~w(content-encoding content-type if-match if-modified-since if-none-match if-range
              if-unmodified-since range sec-websocket-protocol upgrade x-registry-auth
              x-registry-config)
  @covered_prefixes ["x-incus-", "x-docker-"]

  @doc "Whether a lowercase header name is covered by the digest."
  @spec covered?(String.t()) :: boolean()
  def covered?(name), do: name in @covered or String.starts_with?(name, @covered_prefixes)

  @doc "The canonical text of the covered headers."
  @spec canonical([{String.t(), String.t()}]) :: binary()
  def canonical(headers) do
    headers
    |> Enum.map(fn {name, value} -> {String.downcase(name), trim(value)} end)
    |> Enum.filter(fn {name, _} -> covered?(name) end)
    |> Enum.group_by(fn {name, _} -> name end, fn {_, value} -> value end)
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.map_join(fn {name, values} -> name <> ":" <> Enum.join(values, ",") <> "\n" end)
  end

  @doc "The lowercase hex SHA-256 of `canonical/1`."
  @spec sha256([{String.t(), String.t()}]) :: String.t()
  def sha256(headers) do
    :crypto.hash(:sha256, canonical(headers)) |> Base.encode16(case: :lower)
  end

  defp trim(value), do: String.replace(value, ~r/\A[ \t]+|[ \t]+\z/, "")
end
