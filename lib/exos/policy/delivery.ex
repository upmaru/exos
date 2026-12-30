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
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, file} <- :file.open(path, [:raw, :read, :binary]) do
      try do
        # Of the file that is open now, whatever has its name in the meantime.
        with {:ok, info} <- :file.read_file_info(file),
             :ok <- trusted(File.Stat.from_record(info), owner) do
          collect(file, "")
        else
          _ -> @unreadable
        end
      after
        :file.close(file)
      end
    else
      {:error, :enoent} -> :missing
      _ -> @unreadable
    end
  end

  defp trusted(%{uid: owner, mode: mode}, owner) when band(mode, 0o022) == 0, do: :ok
  defp trusted(_, _), do: @unreadable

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
