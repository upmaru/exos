defmodule ExOS.ProviderKit.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos_provider,
      version: "0.1.0-dev",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # A library: a provider starts what it needs under its own supervisor.
  def application, do: [extra_applications: [:crypto, :logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # The versions Macus pins: both ends relay the same raw upgrades.
      {:cowboy, "2.21.0"},
      {:plug_cowboy, "2.9.0"},
      {:exqlite, "~> 0.44"},
      {:jason, "~> 1.4"},
      {:jsonschex, "~> 0.11.2"},
      {:tama_dex, "~> 0.3.0"},
      # The listener is qualified against the handlers that providers mount. Only a
      # provider that needs one of these depends on it at run time.
      {:opsmaru_incus, "~> 0.2.12", only: :test},
      {:opsmaru_containers, "~> 0.5.4", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
