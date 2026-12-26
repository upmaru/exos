defmodule ExOS.StateDirectory do
  @moduledoc """
  Prepares the filesystem paths ExOS owns before its services start.

  The database must live in a directory only the ExOS account can read: in production
  ExOS refuses to start if that directory is a symlink or grants group or world access,
  or if the database is not a private regular file with one link. A new database file
  is created with mode 0600 whatever the process umask, and SQLite gives its WAL and
  shared-memory files the same mode.
  The HTTP socket's stale file from an earlier run is removed. A socket that still
  accepts connections belongs to a running instance and is refused, as is any other
  kind of file at that path.
  """

  import Bitwise, only: [band: 2]

  @doc "Ensures the database directory exists and, when required, is private."
  @spec prepare_database(Path.t(), boolean()) :: :ok | {:error, term()}
  def prepare_database(":memory:", _require_private), do: :ok

  def prepare_database(path, require_private) do
    directory = Path.dirname(path)

    with :ok <- mkdir_private(directory),
         :ok <- if(require_private, do: private_directory(directory), else: :ok),
         :ok <- create_private_file(path),
         :ok <- if(require_private, do: private_file(path), else: :ok) do
      enable_wal(path)
    end
  end

  @doc "Creates a directory that only the ExOS account can read, or checks an existing one."
  @spec prepare_private(Path.t()) :: :ok | {:error, term()}
  def prepare_private(directory) do
    with :ok <- mkdir_private(directory), do: private_directory(directory)
  end

  defp create_private_file(path) do
    case File.open(path, [:write, :exclusive]) do
      {:ok, file} ->
        File.close(file)
        File.chmod(path, 0o600)

      {:error, :eexist} ->
        :ok

      error ->
        error
    end
  end

  defp private_file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, mode: mode, links: 1}} when band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, {:unsafe_database_file, path}}
      error -> error
    end
  end

  # Switching a new database to WAL needs an exclusive lock. Doing it once here keeps the
  # repository's pooled connections from racing for that lock at first boot.
  defp enable_wal(path) do
    with {:ok, db} <- Exqlite.Sqlite3.open(path) do
      try do
        Exqlite.Sqlite3.execute(db, "PRAGMA journal_mode = WAL")
      after
        Exqlite.Sqlite3.close(db)
      end
    end
  end

  @doc "Removes a stale Unix socket and creates the socket's directory."
  @spec prepare_socket(Path.t()) :: :ok | {:error, term()}
  def prepare_socket(path) do
    with :ok <- mkdir_private(Path.dirname(path)) do
      case File.lstat(path) do
        {:ok, %{type: :other}} -> remove_stale_socket(path)
        {:ok, _} -> {:error, {:not_a_socket, path}}
        {:error, :enoent} -> :ok
        error -> error
      end
    end
  end

  @doc "Sets the socket's mode once the listener has created it."
  @spec secure_socket(Path.t(), non_neg_integer()) :: :ok | {:error, term()}
  def secure_socket(path, mode), do: File.chmod(path, mode)

  defp remove_stale_socket(path) do
    case :gen_tcp.connect({:local, path}, 0, [], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:error, {:socket_in_use, path}}

      {:error, _} ->
        File.rm(path)
    end
  end

  defp mkdir_private(directory) do
    case File.lstat(directory) do
      {:ok, _} ->
        :ok

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(directory), do: File.chmod(directory, 0o700)

      error ->
        error
    end
  end

  defp private_directory(directory) do
    case File.lstat(directory) do
      {:ok, %{type: :directory, mode: mode}} when band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, {:unsafe_state_directory, directory}}
      error -> error
    end
  end
end
