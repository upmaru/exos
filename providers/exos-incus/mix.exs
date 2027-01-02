defmodule ExOS.Incus.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos_incus,
      version: "0.1.0-dev",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Only the release starts the provider. Tests start one with settings of their own.
  def application do
    [extra_applications: [:logger]] ++
      if(Mix.env() == :prod, do: [mod: {ExOS.Incus.Application, []}], else: [])
  end

  # The provider kit's raw protocol client serves these tests too.
  defp elixirc_paths(:test),
    do: ["lib", "test/support", Path.expand("../kit/test/support", __DIR__)]

  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:exos_kit, path: "../kit"},
      {:opsmaru_incus, "~> 0.2.15"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
