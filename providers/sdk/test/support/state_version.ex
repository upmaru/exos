defmodule ExOS.StateVersion do
  @moduledoc """
  Compares the format of stored state with its record in a `state.json`, for the tests of
  core and of each provider. `docs/state-versions.md` says what the record is for.
  """
  import ExUnit.Assertions, only: [flunk: 1]
  alias Exqlite.Sqlite3

  @doc """
  The digest of all databases below `directory`: their names, their versions, and each table,
  index and trigger as SQLite reports it. `more` is what else belongs to the format.
  """
  @spec databases(Path.t(), term()) :: String.t()
  def databases(directory, more \\ []) do
    found =
      for path <- directory |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.sort(),
          File.regular?(path),
          File.open!(path, [:read, :binary], &IO.binread(&1, 16)) == "SQLite format 3\0",
          do: [Path.relative_to(path, directory) | format(path)]

    if found == [], do: flunk("There is no database below #{directory}.")
    digest([found, more])
  end

  @doc "The digest of a format that is described by lists, strings and numbers."
  @spec digest(term()) :: String.t()
  def digest(format),
    do: :sha256 |> :crypto.hash(JSON.encode!(format)) |> Base.encode16(case: :lower)

  @doc "Fails if the highest version in `file` does not have `digest`."
  @spec check(Path.t(), String.t()) :: :ok
  def check(file, digest) do
    record = file |> File.read!() |> JSON.decode!()
    versions = if is_map(record), do: Map.keys(record), else: []
    current = length(versions)

    if current == 0 or versions -- Enum.map(1..current, &to_string/1) != [],
      do: flunk("#{file} has to have the versions 1, 2 and so on, without a gap.")

    if record["#{current}"] != digest do
      flunk("""
      The format of the stored state is not the one of version #{current} in #{file}.

      No release has version #{current} yet: replace its digest.
          "#{current}": "#{digest}"
      A release has it: leave that line as it is, and add the next version.
          "#{current + 1}": "#{digest}"

      See docs/state-versions.md.
      """)
    end

    :ok
  end

  defp format(path) do
    {:ok, db} = Sqlite3.open(path, mode: :readonly)

    try do
      [[version]] = rows(db, "PRAGMA user_version")
      [version, rows(db, "SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY 1, 2")]
    after
      Sqlite3.close(db)
    end
  end

  defp rows(db, sql) do
    {:ok, statement} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, statement)
    :ok = Sqlite3.release(db, statement)
    rows
  end
end
