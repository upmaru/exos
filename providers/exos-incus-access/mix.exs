defmodule ExOS.IncusAccess.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos_incus_access,
      version: "0.1.0-dev",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:crypto, :logger]]

  # Core's own code for canonical JSON and for the seed, which needs X-Wing. A second
  # version could read the same seed or list in another way.
  @core for file <- ~w(canonical_json crypto/xwing gateway/seed),
            do: Path.expand("../../lib/exos/#{file}.ex", __DIR__)

  defp elixirc_paths(:test), do: ["lib", "test/support" | @core]
  defp elixirc_paths(_), do: ["lib" | @core]

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:teals, "~> 0.3.0"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
