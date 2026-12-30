defmodule ExOS.Policy.Delivery do
  @moduledoc """
  The two files that ExOS shares with the provisioner of its host.

  `read/2` reads the document that the provisioner delivered. `write_report/2` says what
  became of it, in the format `exos-policy-report/1`. `ExOS.Policy.Store` decides when to
  look and what a document means.
  """

  import Bitwise, only: [band: 2]

  alias ExOS.CanonicalJSON
  alias ExOS.Policy.Document

  @format "exos-policy-report/1"
  @root 0
  @unreadable {:error, :document_unreadable}
  @patience :timer.seconds(5)
  # What tells a file from one that replaced it.
  @identity [:major_device, :inode, :type, :size, :mtime, :ctime]
  @max_waiting 4

  @type outcome :: :active | :missing | {:refused, atom()}
  @type report :: %{
          mode: :baseline | :standalone,
          target: String.t() | nil,
          document: outcome(),
          sha256: String.t() | nil,
          active: %{revision: pos_integer(), digest: String.t()} | nil,
          highest_revision: pos_integer() | nil
        }

  @doc """
  Returns the exact bytes of a delivered document. `owner` is the user ID that the file has
  to belong to. Only tests set another one than root.

  Whoever can write the file decides on the policy of the host. So it has to be a regular
  file under its own name that nobody but its owner can write.
  """
  @spec read(Path.t(), non_neg_integer()) ::
          {:ok, binary()} | :missing | {:error, :document_unreadable | :document_too_large}
  def read(path, owner \\ @root) do
    # Opening a pipe would wait for its writer, and opening a link would follow it.
    case File.lstat(path) do
      {:ok, %{type: :regular} = checked} -> read_checked(path, checked, owner)
      {:error, :enoent} -> :missing
      _ -> @unreadable
    end
  end

  @doc false
  # The path can lead to something else since the check, and Erlang cannot open a file
  # without following a link or waiting for a pipe. So another process opens it, for which
  # nobody waits longer than `patience`, and reads only the file that was checked.
  #
  # A process that waits for a pipe or a disk keeps one of the few threads for files, which
  # the database needs too, and nothing can end it. So the caller remembers it, and starts no
  # other one for the same file. Another file has nothing to do with it, but there are never
  # more than four that wait.
  def read_checked(path, checked, owner, patience \\ @patience) do
    file = Map.take(checked, @identity)

    if List.keymember?(waiting(), file, 1) or length(waiting()) >= @max_waiting,
      do: @unreadable,
      else: read_apart(file, fn -> open(path, checked, owner) end, patience)
  end

  defp waiting do
    for {reader, _} = waits <- Process.get(__MODULE__, []), Process.alive?(reader), do: waits
  end

  defp read_apart(file, read, patience) do
    {reader, ref} = spawn_monitor(fn -> exit({:read, read.()}) end)

    receive do
      {:DOWN, ^ref, _, _, {:read, result}} -> result
      {:DOWN, ^ref, _, _, _} -> @unreadable
    after
      patience ->
        Process.demonitor(ref, [:flush])
        Process.put(__MODULE__, [{reader, file} | waiting()])
        @unreadable
    end
  end

  defp open(path, checked, owner) do
    case :file.open(path, [:raw, :read, :binary]) do
      {:ok, file} ->
        with {:ok, info} <- :file.read_file_info(file),
             :ok <- trusted(File.Stat.from_record(info), checked, owner),
             do: collect(file, ""),
             else: (_ -> @unreadable)

      # The file was there a moment ago. One that is replaced is never missing.
      _ ->
        @unreadable
    end
  end

  # What is open is the file that was checked, and nobody but its owner can write it.
  defp trusted(
         %{major_device: device, inode: inode, uid: owner, mode: mode},
         %{major_device: device, inode: inode},
         owner
       )
       when band(mode, 0o022) == 0,
       do: :ok

  defp trusted(_, _, _), do: @unreadable

  @doc """
  What tells the present file from one that replaced it, at `now` in Unix milliseconds.

  The times of a file are in whole seconds, and a file system gives the inode of a removed
  file to the next one. So two files of one second can look the same. A file from about now
  therefore has no mark yet, and the next look reads it again.
  """
  @spec mark(Path.t(), integer()) :: term() | nil
  def mark(path, now) do
    case File.lstat(path, time: :posix) do
      {:ok, %{ctime: changed}} when abs(changed - div(now, 1000)) <= 1 -> nil
      {:ok, stat} -> Map.take(stat, @identity)
      {:error, reason} -> reason
    end
  end

  # One byte more than the limit is enough to know that the file is too large.
  defp collect(file, bytes) do
    limit = Document.max_bytes()

    case :file.read(file, limit + 1 - byte_size(bytes)) do
      {:ok, more} when byte_size(bytes) + byte_size(more) > limit -> {:error, :document_too_large}
      {:ok, more} -> collect(file, bytes <> more)
      :eof -> {:ok, bytes}
      _ -> @unreadable
    end
  end

  @doc """
  Replaces the report in one step, so that a reader finds the earlier one or the new one.
  Only the account of ExOS and root can read it.
  """
  @spec write_report(Path.t(), report()) :: :ok | {:error, term()}
  def write_report(path, report) do
    draft = path <> ".new"

    # A run that was stopped can have left the draft.
    with :ok <- remove(draft),
         {:ok, file} <- :file.open(draft, [:raw, :write, :exclusive]),
         :ok <- fill(file, draft, encode(report)),
         do: File.rename(draft, path)
  end

  # Before it has any content, only its owner can open the draft.
  defp fill(file, draft, bytes) do
    with :ok <- File.chmod(draft, 0o600), do: :file.write(file, bytes)
  after
    :file.close(file)
  end

  @doc "Removes the report of an earlier run."
  @spec remove(Path.t()) :: :ok | {:error, term()}
  def remove(path) do
    with {:error, :enoent} <- File.rm(path), do: :ok
  end

  defp encode(report) do
    {state, reason} =
      case report.document do
        {:refused, reason} -> {"refused", Atom.to_string(reason)}
        state -> {Atom.to_string(state), nil}
      end

    active = report.active

    CanonicalJSON.encode!(%{
      "format" => @format,
      "mode" => Atom.to_string(report.mode),
      "target" => report.target,
      "document" => %{"state" => state, "reason" => reason, "sha256" => report.sha256},
      "active" => active && %{"revision" => active.revision, "digest" => active.digest},
      "highest_revision" => report.highest_revision
    })
  end
end
