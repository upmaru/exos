defmodule ExOS.MixProject do
  use Mix.Project

  def project do
    [
      app: :exos,
      compilers: [:workspace] ++ Mix.compilers(),
      version: "0.1.0-dev",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [mod: {ExOS.Application, []}, extra_applications: [:crypto, :logger]]
  end

  def cli do
    [preferred_envs: [precommit: :test]]
  end

  # The check of the state version is the same for core and for each provider.
  defp elixirc_paths(:test),
    do: ["lib", "test/support", "providers/sdk/test/support/state_version.ex"]

  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_ecto, "~> 4.7"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, "~> 0.22"},
      {:eventful, "~> 3.4"},
      {:bandit, "~> 1.8"},
      {:tama_dex, "~> 0.3.0"},
      {:teals, "~> 0.3.0"},
      {:jason, "~> 1.4"},
      {:jsonschex, "~> 0.11.2"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "migrations.check": &check_migrations/1,
      "ecto.migrate": ["migrations.check", "ecto.migrate"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["migrations.check", "ecto.drop", "ecto.setup"],
      test: ["migrations.check", "ecto.create --quiet", "ecto.migrate --quiet", "test"],
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --unused",
        "format",
        "credo --strict",
        "test"
      ]
    ]
  end

  # Ecto checks for duplicate versions among pending migrations. Check the
  # entire tree so a locally applied version cannot hide a branch collision.
  defp check_migrations(_args) do
    Path.wildcard("priv/repo/migrations/**/*.{ex,exs}")
    |> Enum.reduce(%{}, fn file, seen ->
      version = migration_version!(file)

      case Map.fetch(seen, version) do
        {:ok, other} ->
          Mix.raise(
            "Duplicate migration version #{version} in #{other} and #{file}. " <>
              "Regenerate the new, unapplied migration with mix ecto.gen.migration <name>."
          )

        :error ->
          Map.put(seen, version, file)
      end
    end)

    :ok
  end

  defp migration_version!(file) do
    case Regex.run(~r/\A([0-9]{14})_.+\.exs\z/, Path.basename(file)) do
      [_, version] -> version
      _ -> Mix.raise("Invalid migration filename #{file}. Use mix ecto.gen.migration <name>.")
    end
  end
end

defmodule Mix.Tasks.Compile.Workspace do
  use Mix.Task.Compiler

  @impl true
  def run(_) do
    inputs = [
      "c_src/workspace.c",
      "c_src/workspace.h",
      "c_src/files.h",
      "c_src/process.h",
      "c_src/git.h",
      "c_src/supervisor.h",
      "c_src/actions.h",
      "c_src/transfer.h",
      "mix.exs"
    ]

    output = "priv/workspace"

    if :os.type() == {:unix, :linux} and Mix.Utils.stale?(inputs, [output]) do
      args = ~w(-std=c11 -O2 -Wall -Wextra -Werror c_src/workspace.c -lcrypto -o) ++ [output]

      case System.cmd(System.get_env("CC", "cc"), args, stderr_to_stdout: true) do
        {_, 0} -> {:ok, []}
        {message, _} -> Mix.raise(message)
      end
    else
      {:noop, []}
    end
  end

  @impl true
  def clean, do: File.rm("priv/workspace")
end
