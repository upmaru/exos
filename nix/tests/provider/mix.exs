defmodule ExOS.TestProvider.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos_test,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [{:exos_provider, path: "../../../providers/sdk"}],
      releases: [exos_test: [include_executables_for: [:unix]]]
    ]
  end

  def application, do: [extra_applications: [:logger], mod: {ExOS.TestProvider, []}]
end
