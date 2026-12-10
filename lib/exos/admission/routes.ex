defmodule ExOS.Admission.Routes do
  @moduledoc """
  Which scope a routed host requires.

  Provider hosts under the seed's domain need a provider scope: `incus.<domain>` needs
  `incus.native` and `docker.<domain>` needs `docker.engine`. The apex `<domain>` serves
  ExOS contexts only, named by the first path segment, and each context authorizes its
  own operations against policy. Phoenix never serves a workload protocol, so other
  paths on the apex are unknown routes. Other hosts are not routed.

  The provider table is fixed here until the router slice derives it from the enabled
  provider modules.
  """

  @providers %{"incus" => "incus.native", "docker" => "docker.engine"}
  @contexts ~w(activity catalog executions ingress journal policy socket workloads)

  @type route :: {:provider, label :: String.t(), scope :: String.t()} | {:context, String.t()}

  @doc "Classifies a request by host and path."
  @spec classify(String.t(), String.t(), String.t()) ::
          {:ok, route()} | {:error, :host_not_routed | :unknown_route}
  def classify(host, path, domain) do
    hostname = host |> String.split(":", parts: 2) |> hd()

    cond do
      hostname == domain -> context(path)
      provider = provider(hostname, domain) -> {:ok, provider}
      true -> {:error, :host_not_routed}
    end
  end

  @doc "The ExOS context names served on the apex host."
  @spec contexts() :: [String.t()]
  def contexts, do: @contexts

  defp provider(hostname, domain) do
    suffix = "." <> domain

    with true <- String.ends_with?(hostname, suffix),
         label = String.replace_suffix(hostname, suffix, ""),
         {:ok, scope} <- Map.fetch(@providers, label) do
      {:provider, label, scope}
    else
      _ -> nil
    end
  end

  defp context(path) do
    segment =
      path
      |> String.split(["?", "#"], parts: 2)
      |> hd()
      |> String.split("/", parts: 3)
      |> Enum.at(1)

    if segment in @contexts, do: {:ok, {:context, segment}}, else: {:error, :unknown_route}
  end
end
