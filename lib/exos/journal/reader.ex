defmodule ExOS.Journal.Reader do
  @moduledoc """
  Metadata pages, the sealed content of single entries and checkpoints.
  Passing a cursor or a sequence does not confer visibility.
  """
  import Ecto.Query
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Content, Cut, Entry, Signer, Visibility, Writer}

  @window 64

  def page(a, cursor) do
    Writer.run(fn ->
      with {:ok, access} <- Visibility.new(a), do: scan(access, cursor)
    end)
  end

  @doc """
  The sealed content of one entry. ExOS cannot open it. An entry that the caller may
  not read is indistinguishable from one that does not exist or has no content.
  """
  def content(a, sequence) do
    Writer.run(fn ->
      with {:ok, access} <- Visibility.new(a),
           %Entry{} = entry <- Repo.get(Entry, sequence) || {:error, :not_found},
           :ok <- Visibility.content(access, entry),
           do: sealed(entry)
    end)
  end

  # The signer appends an entry itself, so it cannot run inside this transaction.
  def checkpoint(a) do
    case Writer.run(fn -> {:ok, Visibility.checkpoint?(a)} end) do
      {:ok, true} -> Signer.issue(a.target)
      {:ok, false} -> {:error, :forbidden}
      error -> error
    end
  end

  defp sealed(%Entry{content_sha256: nil}), do: {:error, :not_found}

  defp sealed(entry) do
    true = Journal.valid?(entry)
    %{"content" => %{"id" => id} = reference} = Journal.metadata(entry)

    case Repo.get_by(Content, journal_sequence: entry.sequence) do
      nil ->
        {:error, :content_removed}

      %Content{id: ^id} = content ->
        true = Content.digest(content) == entry.content_sha256

        {:ok,
         %{
           sequence: entry.sequence,
           content: reference,
           content_sha256: entry.content_sha256,
           sealed: content.sealed
         }}
    end
  end

  defp scan(access, cursor) do
    cut = Cut.current().sequence
    latest = Repo.aggregate(Entry, :max, :sequence) || 0
    from = max(cursor, cut)
    through = min(from + @window, latest)

    rows =
      Repo.all(
        from e in Entry,
          where: e.sequence > ^from and e.sequence <= ^through,
          order_by: e.sequence
      )

    entries =
      for entry <- rows, Visibility.entry?(access, entry) do
        true = Journal.valid?(entry)
        Map.put(Journal.document(entry), "entry_hash", entry.entry_hash)
      end

    page = %{entries: entries, after: max(cursor, through), more: through < latest}
    # Tell a reader that resumes below the cut that entries it asked for are gone.
    {:ok, if(cursor < cut, do: Map.put(page, :pruned_through, cut), else: page)}
  end
end
