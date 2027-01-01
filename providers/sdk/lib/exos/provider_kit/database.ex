defmodule ExOS.ProviderKit.Database do
  @moduledoc false
  # A small SQLite file in the provider's state directory. A commit is on disk when
  # `query!/3` returns, because a receipt must survive a power loss before the
  # backend sees its request.
  alias Exqlite.Sqlite3

  defmodule Error do
    @moduledoc false
    defexception [:message]
  end

  # A file with another version than the caller's is refused. The caller raises `version`
  # with each change of `schema`.
  def open!(path, schema, version) do
    {:ok, db} = Sqlite3.open(path)
    File.chmod!(path, 0o600)

    for pragma <- ["journal_mode = WAL", "synchronous = FULL", "fullfsync = ON"],
        do: execute!(db, "PRAGMA #{pragma}")

    case query!(db, "PRAGMA user_version") do
      [[0]] -> execute!(db, "BEGIN; #{schema}; PRAGMA user_version = #{version}; COMMIT")
      [[^version]] -> :ok
      # Starting over would forget which steps were submitted.
      [[other]] -> raise Error, message: "unknown state version #{other}"
    end

    db
  end

  def execute!(db, sql), do: db |> Sqlite3.execute(sql) |> ok!()

  @doc "Runs `fun` in one transaction and returns its result. If it raises, nothing is stored."
  def transaction!(db, fun) do
    execute!(db, "BEGIN IMMEDIATE")

    try do
      result = fun.()
      execute!(db, "COMMIT")
      result
    rescue
      error ->
        # SQLite has already done this after some errors, such as a full disk.
        Sqlite3.execute(db, "ROLLBACK")
        reraise error, __STACKTRACE__
    end
  end

  def query!(db, sql, args \\ []) do
    statement = db |> Sqlite3.prepare(sql) |> ok!()

    try do
      statement |> Sqlite3.bind(args) |> ok!()
      db |> Sqlite3.fetch_all(statement) |> ok!()
    after
      Sqlite3.release(db, statement)
    end
  end

  defp ok!(:ok), do: :ok
  defp ok!({:ok, value}), do: value
  # SQLite's message names tables and columns, never a bound value.
  defp ok!({:error, reason}), do: raise(Error, message: to_string(reason))
end
