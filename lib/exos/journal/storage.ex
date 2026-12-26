defmodule ExOS.Journal.Storage do
  @moduledoc """
  How much room the journal has. SQLite reuses the pages that pruning frees but does
  not give them back to the filesystem, so both count. The WAL needs new space
  whatever the database can reuse, so part of the floor must be free on the disk.
  """

  alias ExOS.Repo
  alias ExOS.Workspace.Resolver

  @wal_bytes 32 * 1_048_576

  @doc """
  The bytes missing to `floor`, or 0. Pruning can make up for a lack of pages, but not
  for a disk that something else has filled, which is `:disk_full`.
  """
  @spec missing(non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, :disk_full | :unmeasurable}
  def missing(0), do: {:ok, 0}

  def missing(floor) do
    with {:ok, free} <- free() do
      cond do
        free >= floor -> {:ok, 0}
        free < min(floor, @wal_bytes) -> {:error, :disk_full}
        true -> {:ok, max(floor - free - reusable(), 0)}
      end
    end
  end

  defp free do
    case Application.get_env(:exos, __MODULE__) do
      nil -> Repo.config()[:database] |> Path.dirname() |> free()
      probe -> probe.()
    end
  end

  @doc "Free bytes for this account on the filesystem that holds `directory`."
  @spec free(Path.t()) :: {:ok, non_neg_integer()} | {:error, :unmeasurable}
  def free(directory), do: free(:os.type(), directory)

  # The packaged service has to work without any other program.
  defp free({:unix, :linux}, directory) do
    with {:error, _} <- Resolver.free(directory), do: {:error, :unmeasurable}
  end

  # Development on macOS, where the native helper is not built.
  defp free(_, directory) do
    with {output, 0} <-
           System.cmd("/bin/df", ["-Pk", directory],
             env: [{"LC_ALL", "C"}],
             stderr_to_stdout: true
           ),
         [_, kilobytes] <- Regex.run(~r/\s\d+\s+\d+\s+(\d+)\s+\d+%\s[^\n]*\n\z/, output) do
      {:ok, String.to_integer(kilobytes) * 1024}
    else
      _ -> {:error, :unmeasurable}
    end
  end

  defp reusable do
    %{rows: [[pages]]} = Repo.query!("PRAGMA freelist_count")
    %{rows: [[size]]} = Repo.query!("PRAGMA page_size")
    pages * size
  end
end
