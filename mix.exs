defmodule ExOS.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos,
      version: "0.1.0-dev",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod
    ]
  end

  def application do
    [mod: {ExOS.Application, []}, extra_applications: [:logger]]
  end
end
