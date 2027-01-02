defmodule ExOS.IncusAccess.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos_incus_access,
      version: "0.1.0-dev",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      # The check of the state version can read databases too. There is none here.
      elixirc_options: [no_warn_undefined: [Exqlite.Sqlite3]],
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Only the release starts the program. Tests start one with settings of their own.
  def application do
    [extra_applications: [:crypto, :logger, :public_key, :ssl]] ++
      if(Mix.env() == :prod, do: [mod: {ExOS.IncusAccess.Application, []}], else: [])
  end

  # Core's own code for canonical JSON and for the seed, which needs X-Wing. A second
  # version could read the same seed or list in another way.
  @core for file <- ~w(canonical_json crypto/xwing gateway/seed),
            do: Path.expand("../../lib/exos/#{file}.ex", __DIR__)

  # The check of the state version is the same for core and for each provider.
  defp elixirc_paths(:test) do
    version = Path.expand("../kit/test/support/state_version.ex", __DIR__)
    ["lib", "test/support", version | @core]
  end

  defp elixirc_paths(_), do: ["lib" | @core]

  defp deps do
    [
      {:cowboy, "~> 2.21"},
      {:jason, "~> 1.4"},
      {:opsmaru_incus, "~> 0.2.13"},
      {:teals, "~> 0.3.0"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
