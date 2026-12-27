defmodule ExOS.OldDatabase do
  @moduledoc """
  A database file at an earlier migration, for tests of the migrations after it. The
  repository of the calling process points at it until `fun` returns.

  Write its rows with SQL. The schemas describe the newest version.
  """
  alias ExOS.{CanonicalJSON, Journal, Repo}
  alias ExOS.Journal.{Entry, Writer}

  def at(dir, version, fun) do
    options = [
      name: nil,
      database: Path.join(dir, "old.db"),
      pool: DBConnection.ConnectionPool,
      pool_size: 1,
      log: false
    ]

    {:ok, repo} = ExUnit.Callbacks.start_supervised({Repo, options}, id: make_ref())
    previous = Repo.put_dynamic_repo(repo)

    try do
      migrate(to: version)
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  # The application migrates before its writer starts, and one migration insists on it.
  def migrate(options \\ [all: true]) do
    writer = Process.whereis(Writer)
    Process.unregister(Writer)

    try do
      repo = Repo.get_dynamic_repo()
      Ecto.Migrator.run(Repo, migrations(), :up, [log: false, dynamic_repo: repo] ++ options)
    after
      Process.register(writer, Writer)
    end
  end

  def rollback(version) do
    repo = Repo.get_dynamic_repo()
    Ecto.Migrator.run(Repo, migrations(), :down, to: version, log: false, dynamic_repo: repo)
  end

  # Migrations of the test database are loaded already, and loading them again warns.
  defp migrations do
    for file <- Path.wildcard("priv/repo/migrations/*.exs") do
      {version, _} = file |> Path.basename() |> Integer.parse()
      [_, name] = Regex.run(~r/\Adefmodule (\S+) do/, File.read!(file))
      module = Module.concat([name])
      unless Code.ensure_loaded?(module), do: Code.require_file(file)
      {version, module}
    end
  end

  @doc "Appends an entry to the chain and returns its sequence."
  def append(kind, metadata, actor \\ %{}) do
    {last, previous} =
      case Repo.query!(
             "SELECT sequence, entry_hash FROM journal_entries ORDER BY sequence DESC LIMIT 1"
           ).rows do
        [[sequence, hash]] -> {sequence, hash}
        [] -> {0, String.duplicate("0", 64)}
      end

    actor = Map.merge(%{target: "host", principal: "owner", gateway: "macus"}, actor)

    entry =
      struct!(
        %Entry{
          sequence: last + 1,
          recorded_at: 100,
          kind: kind,
          metadata: CanonicalJSON.encode!(metadata),
          previous_hash: previous
        },
        actor
      )

    insert("journal_entries", %{
      sequence: entry.sequence,
      recorded_at: entry.recorded_at,
      kind: kind,
      target: entry.target,
      principal: entry.principal,
      gateway: entry.gateway,
      metadata: entry.metadata,
      previous_hash: previous,
      entry_hash: Journal.hash(entry)
    })

    entry.sequence
  end

  def insert(table, row) do
    {columns, values} = Enum.unzip(row)
    marks = Enum.map_join(columns, ", ", fn _ -> "?" end)
    Repo.query!("INSERT INTO #{table} (#{Enum.join(columns, ", ")}) VALUES (#{marks})", values)
  end

  def tables do
    Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows |> List.flatten()
  end
end
