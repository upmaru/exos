defmodule ExOS.Journal.Reader do
  @moduledoc """
  Metadata pages, the sealed content of single entries and checkpoints.
  Passing a cursor or a sequence does not confer visibility.
  """
  import Ecto.Query
  alias ExOS.{Journal, Repo}
  alias ExOS.Journal.{Content, Cut, Entry, Filter, Signer, Visibility, Writer}

  @window 64

  @doc """
  The entries after `cursor` that the caller may read, and of these the ones that `filter`
  keeps. A filtered page says so, because it does not prove that the journal is complete.
  """
  def page(a, cursor, filter \\ nil) do
    Writer.run(fn ->
      with {:ok, access} <- Visibility.new(a),
           {:ok, filter} <- Filter.resolve(filter, seen(access)),
           do: scan(access, cursor, untargeted(filter, access))
    end)
  end

  defp seen(%{journal: true}), do: :every
  defp seen(%{caller: a}), do: a.target

  # An entry without a target belongs to the host. These readers see it, on the host ID.
  defp untargeted(%{target: host} = filter, %{caller: %{target: host}} = access)
       when access.host or access.journal,
       do: Filter.with_untargeted(filter)

  defp untargeted(filter, _), do: filter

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

  defp scan(access, cursor, filter) do
    cut = Cut.current().sequence
    latest = Repo.aggregate(Entry, :max, :sequence) || 0
    from = max(cursor, cut)
    through = Filter.through(filter, access, {from, latest}, @window)

    rows =
      from(e in Entry,
        where: e.sequence > ^from and e.sequence <= ^through,
        order_by: e.sequence
      )
      |> Filter.entries(filter)

    entries =
      for entry <- rows, Visibility.entry?(access, entry) do
        true = Journal.valid?(entry)
        Map.put(Journal.document(entry), "entry_hash", entry.entry_hash)
      end

    page = %{entries: entries, after: max(cursor, through), more: through < latest}
    page = if filter, do: Map.put(page, :filtered, true), else: page
    # Tell a reader that resumes below the cut that entries it asked for are gone.
    {:ok, if(cursor < cut, do: Map.put(page, :pruned_through, cut), else: page)}
  end
end
