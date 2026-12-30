defmodule ExOS.IncusAccess.Files do
  @moduledoc """
  Files for one user only, written so that a stop at any point leaves each of them complete,
  absent, or under a name that nothing reads.

  `done` is called with the name of each operation after it, so that a test can stop there.
  No function removes anything after an error. The next start does that.
  """

  import Bitwise, only: [band: 2]

  @type done :: (String.t() -> term())
  @type owner :: non_neg_integer()

  @doc "Makes a file that must not exist. It has its mode before it has any content."
  @spec create(Path.t(), non_neg_integer(), binary(), done()) :: :ok | {:error, atom()}
  def create(path, mode, content, done) do
    name = Path.basename(path)

    # A raw file stays in this process, so no other one has the content in a message.
    with {:ok, file} <- :file.open(path, [:raw, :binary, :write, :exclusive]) do
      done.("create #{name}")

      with :ok <- File.chmod(path, mode),
           done.("protect #{name}"),
           :ok <- :file.write(file, content),
           done.("write #{name}"),
           :ok <- :file.sync(file) do
        done.("flush #{name}")
        :ok
      end
      |> close(file)
    end
  end

  @doc "Makes a directory that must not exist."
  @spec create_directory(Path.t(), done()) :: :ok | {:error, atom()}
  def create_directory(path, done) do
    with :ok <- File.mkdir(path),
         done.("create the directory"),
         :ok <- File.chmod(path, 0o700) do
      done.("protect the directory")
      :ok
    end
  end

  @doc "Puts the names in a directory on the disk."
  @spec flush(Path.t()) :: :ok | {:error, atom()}
  def flush(directory) do
    with {:ok, file} <- :file.open(directory, [:raw, :read, :directory]),
         do: file |> :file.sync() |> close(file)
  end

  # Also after an error, so that a full disk does not leave one more file open each time.
  defp close(result, file) do
    closed = :file.close(file)
    with :ok <- result, do: closed
  end

  @doc """
  Puts a file with mode 0600 in the place of another one, or of none. It is not flushed, so
  this is only for `/run`.
  """
  @spec replace(Path.t(), binary()) :: :ok | {:error, atom()}
  def replace(path, content) do
    draft = path <> ".new"

    with :ok <- discard(draft),
         :ok <- File.touch(draft),
         :ok <- File.chmod(draft, 0o600),
         :ok <- File.write(draft, content),
         do: File.rename(draft, path)
  end

  @doc "Removes a file that may be gone already."
  @spec discard(Path.t()) :: :ok | {:error, atom()}
  def discard(path), do: with({:error, :enoent} <- File.rm(path), do: :ok)

  @doc "Reads a regular file of at most 64 KiB with exactly this mode and owner."
  @spec read(Path.t(), non_neg_integer(), owner()) :: {:ok, binary()} | {:error, atom()}
  def read(path, mode, owner) do
    case File.lstat(path) do
      {:ok, %{type: :regular, uid: ^owner, mode: found, size: size}}
      when band(found, 0o7777) == mode and size <= 65_536 ->
        :file.read_file(path, [:raw])

      {:ok, _} ->
        {:error, :unusable}

      error ->
        error
    end
  end

  @doc "Whether only this owner can use the directory."
  @spec private(Path.t(), owner()) :: :ok | {:error, atom()}
  def private(directory, owner) do
    case File.lstat(directory) do
      {:ok, %{type: :directory, uid: ^owner, mode: mode}} when band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, :unusable}
      error -> error
    end
  end
end
