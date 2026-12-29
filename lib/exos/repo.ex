defmodule ExOS.Repo do
  @moduledoc "ExOS's durable state: an Ecto repository on SQLite in the protected state directory."
  use Ecto.Repo, otp_app: :exos, adapter: Ecto.Adapters.SQLite3

  @doc """
  Migrates at start, for `Ecto.Migrator`.

  Raises before any change if the database has applied a migration that this version does
  not have. One that is newer than all of its own is from a later version of ExOS, whose
  state must be kept. One between its own is from an earlier implementation, whose tables are
  not the ones that this version uses.
  """
  def migrate(repo, direction, options) do
    {missing, own} = repo |> Ecto.Migrator.migrations() |> Enum.split_with(&missing?/1)
    newest = own |> Enum.map(&elem(&1, 1)) |> Enum.max()
    versions = Enum.map(missing, &elem(&1, 1))

    case {versions, Enum.filter(versions, &(&1 > newest))} do
      {[], []} -> Ecto.Migrator.run(repo, direction, options)
      {earlier, []} -> raise earlier_implementation(repo, earlier)
      {_, later} -> raise later_version(repo, later)
    end
  end

  defp later_version(repo, versions) do
    "The database #{repo.config()[:database]} was used by a later version of ExOS " <>
      "(migrations #{Enum.join(versions, ", ")}), and this version changes nothing in it. " <>
      "Start the later version again, or put back a copy of the state from before it."
  end

  defp earlier_implementation(repo, versions) do
    "The database #{repo.config()[:database]} is from an earlier implementation " <>
      "(migrations #{Enum.join(versions, ", ")}) and is not upgraded. " <>
      "Delete it, and ExOS makes a new one."
  end

  defp missing?({:up, _, "** FILE NOT FOUND **"}), do: true
  defp missing?(_), do: false
end
