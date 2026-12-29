defmodule ExOS.IncusAccess.Listener do
  @moduledoc """
  Whether this Incus answers at the address that the provider will use. The host sets the
  listener up. This program only looks.
  """

  @timeout 5_000

  @type refusal :: {:error, :listener_conflict | :listener_unavailable | :other_certificate}

  @doc "The host and port of an HTTPS origin. Raises for anything else."
  @spec origin!(String.t()) :: {String.t(), :inet.port_number()}
  def origin!(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
          uri
      when is_binary(host) and host != "" and port in 1..65_535 and uri.path in [nil, "", "/"] ->
        {host, port}

      _ ->
        raise ArgumentError, "the URL of Incus has to be an HTTPS origin"
    end
  end

  @doc """
  Compares the URL with the address that Incus is set to, and the certificate that is served
  there with the one that Incus names on its Unix socket.
  """
  @spec check(String.t(), String.t(), String.t()) :: :ok | refusal()
  def check(url, address, fingerprint) do
    {host, port} = origin!(url)

    if elsewhere?(address, host, port),
      do: {:error, :listener_conflict},
      else: shown(host, port, fingerprint)
  end

  # Without an address Incus does not listen at all, so nobody answers or somebody else does.
  defp elsewhere?("", _, _), do: false

  defp elsewhere?(address, host, port) do
    {other, other_port} = split(address)

    other_port != port or
      not (wildcard?(other) or name?(host) or name?(other) or ip(other) == ip(host))
  end

  # As in Incus: a host with or without a port, and an IPv6 address in brackets if it has one.
  defp split(address) do
    pattern = ~r/\A(?:\[(?<ipv6>.*)\]|(?<host>[^:]*))(?::(?<port>[0-9]{1,5}))?\z/

    case Regex.named_captures(pattern, address) do
      %{"ipv6" => ipv6, "host" => host, "port" => ""} -> {ipv6 <> host, 8443}
      %{"ipv6" => ipv6, "host" => host, "port" => port} -> {ipv6 <> host, String.to_integer(port)}
      nil -> {address, 8443}
    end
  end

  defp wildcard?(host), do: host == "" or ip(host) in [{0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0}]

  # A name can mean any address. The certificate decides.
  defp name?(host), do: ip(host) == nil

  defp ip(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, ip} -> ip
      _ -> nil
    end
  end

  # It trusts nothing that it is shown. It sends nothing either, and only compares.
  defp shown(host, port, fingerprint) do
    options = [verify: :verify_none, versions: [:"tlsv1.3", :"tlsv1.2"], log_level: :none]

    with {:ok, socket} <- :ssl.connect(ip(host) || to_charlist(host), port, options, @timeout),
         certificate = :ssl.peercert(socket),
         :ssl.close(socket),
         {:ok, der} <- certificate do
      if Base.encode16(:crypto.hash(:sha256, der), case: :lower) == fingerprint,
        do: :ok,
        else: {:error, :other_certificate}
    else
      _ -> {:error, :listener_unavailable}
    end
  end
end
