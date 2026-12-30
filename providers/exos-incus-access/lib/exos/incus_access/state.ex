defmodule ExOS.IncusAccess.State do
  @moduledoc """
  The state directory at a start and with a list: what is there, what has to be made, and
  what an interrupted run left.
  """

  require Logger

  alias ExOS.IncusAccess.{AccessList, Files, Pair, Record}

  @type damaged :: {:error, :state_damaged, [%{id: String.t(), generation: pos_integer()}]}

  @doc """
  Reads the state. `present` is the check of the present pair, or `:none`.

  With `state_damaged` no file was changed. The IDs come from the names of the directories.
  Otherwise everything is removed that the record does not name.
  """
  @spec open(Path.t(), Files.owner(), integer()) ::
          {:ok, Record.t(), :none | {:ok, %{not_after: integer()}} | {:error, :not_valid}}
          | damaged()
  def open(directory, owner, now) do
    with :ok <- Files.private(directory, owner),
         {:ok, found} <- Pair.directories(directory),
         {:ok, record} <- load(directory, owner, found),
         present when present != {:error, :state_damaged} <- check(record, now) do
      clean(record, found)
      {:ok, record, present}
    else
      _ -> {:error, :state_damaged, ids(directory)}
    end
  end

  @doc """
  Keeps the numbers of an accepted list, and makes a pair if there is none or if the list
  asks for a higher generation.

  The numbers are written first. So a pair without a record is never what a stop left.
  """
  @spec prepare(Record.t(), AccessList.t(), integer(), Files.done()) ::
          {:ok, Record.t()} | {:error, term()}
  def prepare(record, list, now, done \\ fn _ -> :ok end) do
    with {:ok, record} <- Record.see(record, list, done) do
      case Record.present(record) do
        {pair, _} when pair.generation >= list.generation -> {:ok, record}
        _ -> make(record, list.generation, now, done)
      end
    end
  end

  @doc "The record of a damaged state, if it is whole itself and nobody else could write it."
  @spec record(Path.t(), Files.owner()) :: Record.t() | nil
  def record(directory, owner) do
    with :ok <- Files.private(directory, owner),
         {:ok, %{pairs: [_ | _]} = record} <- Record.load(directory, owner) do
      record
    else
      _ -> nil
    end
  end

  @doc """
  Removes the record and then every pair. The entries in Incus have to be gone before,
  because the names of the directories are the last that is known of them.
  """
  @spec clear(Path.t(), Files.done()) :: :ok | {:error, atom()}
  def clear(directory, done \\ fn _ -> :ok end) do
    with :ok <- Record.remove(directory),
         done.("remove the record"),
         {:ok, found} <- Pair.directories(directory),
         do: clear(found, directory, done)
  end

  defp clear([], _, _), do: :ok

  defp clear([pair | others], directory, done) do
    with :ok <- Pair.remove(pair, directory) do
      done.("remove a pair")
      clear(others, directory, done)
    end
  end

  defp make(record, generation, now, done) do
    with {:ok, pair} <- Pair.make(record.directory, generation, record.owner, now, done),
         do: Record.move(record, :make, pair, done)
  end

  # Whoever loses the record alone still has a directory with a key.
  defp load(directory, owner, found) do
    case Record.load(directory, owner) do
      {:error, :none} when found == [] -> {:ok, Record.new(directory, owner)}
      other -> other
    end
  end

  defp check(record, now) do
    case Record.present(record) do
      nil -> :none
      {pair, _} -> Pair.check(pair, record.directory, record.owner, now)
    end
  end

  # What stays here does no harm. Nothing reads it, and Incus does not know it.
  defp clean(record, found) do
    known = for {pair, _} <- record.pairs, do: Pair.directory(pair)

    for pair <- found, Pair.directory(pair) not in known do
      with {:error, reason} <- Pair.remove(pair, record.directory),
           do: Logger.warning("Could not remove an unfinished certificate: #{reason}")
    end
  end

  defp ids(directory) do
    case Pair.directories(directory) do
      {:ok, found} -> found
      _ -> []
    end
  end
end
