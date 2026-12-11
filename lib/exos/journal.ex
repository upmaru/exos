defmodule ExOS.Journal do
  @moduledoc """
  The append-only execution journal (`add-execution-journal`, upmaru/exos#9).

  Each entry has a sequence, a time in Unix milliseconds, a kind, the target, principal
  and gateway where known, canonical JSON metadata, an optional content digest and a
  hash chain:

      entry_hash = SHA-256("exos-journal/1" <> <<0>> <> canonical JSON of
        sequence, recorded_at, kind, target, principal, gateway, metadata,
        content_sha256 and previous_hash)

  The first entry's `previous_hash` is 64 zeros. Database triggers refuse updates and
  deletes. Appends fail closed: any failure is `:journal_unavailable`.

  This slice records `routed_request` and `refusal` entries. Sealed content,
  checkpoints, read routes and retention follow #9 tasks 2.2, 3.1, 5.1 and 5.2.

  Writes go through `ExOS.Journal.Writer`, which never commits a job its caller has
  stopped waiting for. The write functions accept its options: `:writer` (the server),
  `:start_within` and `:timeout`.
  """

  import Ecto.Query

  alias ExOS.CanonicalJSON
  alias ExOS.Journal.{AssertionUse, Entry, Writer}
  alias ExOS.Repo

  @genesis String.duplicate("0", 64)
  @domain "exos-journal/1" <> <<0>>

  @type attrs :: %{
          required(:kind) => String.t(),
          optional(:target) => String.t() | nil,
          optional(:principal) => String.t() | nil,
          optional(:gateway) => String.t() | nil,
          optional(:metadata) => map()
        }

  @doc "Appends one entry. Options: `:now` (Unix ms) and the writer options."
  @spec append(attrs(), keyword()) :: {:ok, Entry.t()} | {:error, :journal_unavailable}
  def append(attrs, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)

    fn -> insert_entry(attrs, now) end
    |> Writer.run(writer_opts(opts))
    |> unavailable_unless([])
  end

  @doc """
  Appends a `refusal` entry unless one with the same gateway, `assertion_id` and
  `code` in its metadata already exists, which bounds the refusals one signed
  assertion can add however often it is replayed. Returns `{:ok, :duplicate}` when
  the refusal is already journaled.
  """
  @spec refuse(attrs(), keyword()) ::
          {:ok, Entry.t() | :duplicate} | {:error, :journal_unavailable}
  def refuse(%{gateway: gateway, metadata: %{"assertion_id" => id, "code" => code}} = attrs, opts)
      when is_binary(gateway) and is_binary(id) and is_binary(code) do
    now = Keyword.get_lazy(opts, :now, &now/0)

    fn ->
      if refused?(gateway, id, code),
        do: {:ok, :duplicate},
        else: insert_entry(Map.put(attrs, :kind, "refusal"), now)
    end
    |> Writer.run(writer_opts(opts))
    |> unavailable_unless([])
  end

  @doc """
  Claims an assertion ID and appends its `routed_request` entry in one transaction.
  A second claim of the same `(gateway, assertion ID)` is `:assertion_replayed` and
  leaves nothing behind. Expired claims are pruned in the same transaction.
  """
  @spec admit(
          %{gateway: String.t(), assertion_id: String.t(), expires_at: integer()},
          attrs(),
          keyword()
        ) ::
          {:ok, Entry.t()} | {:error, :assertion_replayed | :journal_unavailable}
  def admit(claim, attrs, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)

    fn ->
      Repo.delete_all(from(u in AssertionUse, where: u.expires_at < ^now))

      with :ok <- unclaimed(claim),
           {:ok, entry} <- insert_entry(attrs, now),
           {:ok, _} <- claim |> Map.put(:journal_sequence, entry.sequence) |> insert_claim() do
        {:ok, entry}
      end
    end
    |> Writer.run(writer_opts(opts))
    |> unavailable_unless([:assertion_replayed])
  end

  @doc "The time of the latest entry, used as a persisted clock high-water mark."
  @spec latest_recorded_at() :: {:ok, integer() | nil} | {:error, :journal_unavailable}
  def latest_recorded_at do
    {:ok, Repo.one(from(e in Entry, select: max(e.recorded_at)))}
  rescue
    _ -> {:error, :journal_unavailable}
  end

  @doc "Recomputes every entry's hash and link. Returns the last sequence or the first bad one."
  @spec verify_chain() :: {:ok, non_neg_integer()} | {:error, {:broken_at, pos_integer()}}
  def verify_chain do
    Entry
    |> order_by(asc: :sequence)
    |> Repo.all()
    |> Enum.reduce_while({:ok, 0, @genesis}, fn entry, {:ok, sequence, previous} ->
      if entry.sequence == sequence + 1 and entry.previous_hash == previous and
           entry.entry_hash == hash(entry) do
        {:cont, {:ok, entry.sequence, entry.entry_hash}}
      else
        {:halt, {:error, {:broken_at, entry.sequence}}}
      end
    end)
    |> case do
      {:ok, sequence, _} -> {:ok, sequence}
      error -> error
    end
  end

  @doc "Decodes an entry's metadata."
  @spec metadata(Entry.t()) :: map()
  def metadata(%Entry{metadata: metadata}), do: Jason.decode!(metadata)

  @doc false
  def hash(%Entry{} = entry) do
    document =
      %{
        "sequence" => entry.sequence,
        "recorded_at" => entry.recorded_at,
        "kind" => entry.kind,
        "target" => entry.target,
        "principal" => entry.principal,
        "gateway" => entry.gateway,
        "metadata" => Jason.decode!(entry.metadata),
        "content_sha256" => entry.content_sha256,
        "previous_hash" => entry.previous_hash
      }
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    :crypto.hash(:sha256, @domain <> CanonicalJSON.encode!(document))
    |> Base.encode16(case: :lower)
  end

  defp insert_entry(attrs, now) do
    {sequence, previous_hash} =
      case Repo.one(
             from(e in Entry,
               order_by: [desc: e.sequence],
               limit: 1,
               select: {e.sequence, e.entry_hash}
             )
           ) do
        nil -> {1, @genesis}
        {sequence, hash} -> {sequence + 1, hash}
      end

    with {:ok, metadata} <- CanonicalJSON.encode(Map.get(attrs, :metadata, %{})) do
      entry = %Entry{
        sequence: sequence,
        recorded_at: now,
        kind: Map.fetch!(attrs, :kind),
        target: attrs[:target],
        principal: attrs[:principal],
        gateway: attrs[:gateway],
        metadata: metadata,
        previous_hash: previous_hash
      }

      Repo.insert(%{entry | entry_hash: hash(entry)})
    end
  end

  # Writes are serialized by the writer, so this check and the insert cannot interleave
  # with another claim. The primary key still refuses a duplicate if they ever did.
  defp unclaimed(%{gateway: gateway, assertion_id: id}) do
    query = from(u in AssertionUse, where: u.gateway == ^gateway and u.assertion_id == ^id)
    if Repo.exists?(query), do: {:error, :assertion_replayed}, else: :ok
  end

  # Matches the partial expression index journal_entries_refusals exactly, so SQLite
  # answers from the index.
  defp refused?(gateway, id, code) do
    query =
      from(e in Entry,
        where:
          e.kind == "refusal" and e.gateway == ^gateway and
            fragment("json_extract(?, '$.assertion_id')", e.metadata) == ^id and
            fragment("json_extract(?, '$.code')", e.metadata) == ^code
      )

    Repo.exists?(query)
  end

  defp writer_opts(opts) do
    opts
    |> Keyword.take([:writer, :start_within, :timeout])
    |> Enum.map(fn
      {:writer, server} -> {:server, server}
      other -> other
    end)
  end

  defp insert_claim(claim), do: claim |> AssertionUse.changeset() |> Repo.insert()

  defp unavailable_unless({:ok, _} = ok, _passthrough), do: ok

  defp unavailable_unless({:error, reason} = error, passthrough) do
    if reason in passthrough, do: error, else: {:error, :journal_unavailable}
  end

  defp now, do: System.os_time(:millisecond)
end
