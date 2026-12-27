defmodule ExOS.Repo do
  @moduledoc "ExOS's durable state: an Ecto repository on SQLite in the protected state directory."
  use Ecto.Repo, otp_app: :exos, adapter: Ecto.Adapters.SQLite3

  @doc """
  Migrates at start, for `Ecto.Migrator`.

  Raises before any change if the database has applied a migration that this version left
  out between its own. Such a database is from an earlier implementation, and its tables are
  not the ones that this version uses. A migration after the newest one here is from a later
  version and is let through.
  """
  def migrate(repo, direction, options) do
    migrations = Ecto.Migrator.migrations(repo)
    newest = migrations |> Enum.reject(&missing?/1) |> Enum.map(&elem(&1, 1)) |> Enum.max()

    case for({_, version, _} = m <- migrations, missing?(m) and version < newest, do: version) do
      [] ->
        Ecto.Migrator.run(repo, direction, options)

      versions ->
        raise "The database #{repo.config()[:database]} is from an earlier implementation " <>
                "(migrations #{Enum.join(versions, ", ")}) and is not upgraded. " <>
                "Delete it, and ExOS makes a new one."
    end
  end

  defp missing?({:up, _, "** FILE NOT FOUND **"}), do: true
  defp missing?(_), do: false
end
