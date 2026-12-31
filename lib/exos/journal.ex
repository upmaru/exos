defmodule ExOS.Journal do
  @moduledoc """
  The append-only execution journal (`add-execution-journal`, upmaru/exos#9).

  Each entry has a sequence, a time in Unix milliseconds, a kind, the target, principal
  and gateway where known, the namespace within the target (`ExOS.Journal.Namespace`),
  canonical JSON metadata, an optional content digest and a hash chain:

      entry_hash = SHA-256("exos-journal/1" <> <<0>> <> canonical JSON of
        sequence, recorded_at, kind, target, namespace, principal, gateway, metadata,
        content_sha256 and previous_hash)

  A field without a value is left out. Only `namespace` is always there, as `null` for an
  entry that belongs to none, so a reader sees that nobody forgot it.

  The first entry's `previous_hash` is 64 zeros. After a verified prefix is removed
  (`ExOS.Journal.Cut`), the chain starts at the hash of that cut. Database triggers
  refuse updates and any other delete. Appends fail closed: any failure is
  `:journal_unavailable`.

  Entries include routed requests, refusals, execution receipts and capability
  intents, denials and outcomes. The metadata API uses the same document
  as the checkpoint verifier. An entry can carry content sealed to the gateway's
  reader key (`ExOS.Journal.Content`). A change of reader key is journaled as a
  `policy` entry before any content sealed to the new key.

  Appends go through `ExOS.Journal.Writer`, which checks caller liveness and
  deadlines. The write functions accept its options: `:writer` (the server),
  `:start_within` and `:timeout`.
  """

  import Ecto.Query
  require Logger

  alias ExOS.{Assertion, CanonicalJSON, Repo}
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.{AssertionUse, Content, Cut, Entry, Namespace, Writer}

  @genesis String.duplicate("0", 64)
  @domain "exos-journal/1" <> <<0>>

  @doc "Appends as part of a larger write owned by the journal writer."
  def append_in_transaction(attrs, now) do
    if self() == Process.whereis(Writer) and Repo.in_transaction?() do
      insert_entry(attrs, now)
    else
      {:error, :journal_unavailable}
    end
  end

  @type attrs :: %{
          required(:kind) => String.t(),
          optional(:target) => String.t() | nil,
          optional(:namespace) => String.t() | nil,
          optional(:principal) => String.t() | nil,
          optional(:gateway) => String.t() | nil,
          optional(:metadata) => map(),
          optional(:content) => Content.t()
        }

  @doc """
  Appends one entry. Options: `:now` (Unix ms) and the writer options.

  `:reader_key_changed` means the content was sealed to a key that has since been
  rotated or withdrawn. Nothing was written. Seal the content again and retry.
  """
  @spec append(attrs(), keyword()) ::
          {:ok, Entry.t()} | {:error, :journal_unavailable | :reader_key_changed}
  def append(attrs, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)

    fn -> insert_entry(attrs, now) end
    |> Writer.run(writer_opts(opts))
    |> unavailable_unless([:reader_key_changed])
  end

  @doc """
  Journals the reader key in the current seed if it differs from the last one
  journaled. Without a usable seed the reader key is unknown, not withdrawn, so
  nothing is written.
  """
  @spec sync_reader_key() :: :ok | {:error, :journal_unavailable}
  def sync_reader_key do
    # Read the seed inside the writer. A stale read could journal an old key last.
    with {:ok, _} <- Writer.run(fn -> record_current_key(now()) end), do: :ok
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

  Besides the options of `append/2` it takes `:content` for the entry, and
  `reader_key: :required` to refuse without a reader key even if there is no content.
  The key is checked inside the write, because it can change while the write waits.
  """
  @spec admit(Assertion.t(), map(), keyword()) ::
          {:ok, Entry.t()}
          | {:error,
             :assertion_replayed
             | :clock_unreliable
             | :journal_unavailable
             | :reader_key_changed
             | :reader_key_unavailable}
  def admit(%Assertion{} = assertion, metadata, opts) do
    now = Keyword.get_lazy(opts, :now, &now/0)
    skew = Keyword.get(opts, :skew_ms, 30_000)

    claim = %{
      gateway: assertion.gateway,
      assertion_id: assertion.id,
      expires_at: assertion.deadline + skew
    }

    attrs = %{
      kind: "routed_request",
      principal: assertion.principal,
      target: assertion.target,
      gateway: assertion.gateway,
      metadata: metadata,
      content: opts[:content]
    }

    fn ->
      with :ok <- external(assertion.principal),
           {:ok, _} <- reader(opts[:reader_key]),
           :ok <- prune_claims(now, skew),
           :ok <- unclaimed(claim),
           {:ok, entry} <- insert_entry(attrs, now),
           {:ok, _} <- claim |> Map.put(:journal_sequence, entry.sequence) |> insert_claim() do
        {:ok, entry}
      end
    end
    |> Writer.run(writer_opts(opts))
    |> unavailable_unless([
      :assertion_replayed,
      :clock_unreliable,
      :reader_key_changed,
      :reader_key_unavailable
    ])
  end

  defp reader(:required), do: Content.require_reader()
  defp reader(nil), do: {:ok, nil}

  # Entries of ExOS itself carry this name, so no request may be journaled under it.
  defp external("system:exos"), do: {:error, :reserved_principal}
  defp external(_), do: :ok

  # Another writer job may have advanced the high-water mark since admission
  # checked it. Recheck under the write lock, and retain every claim that could
  # still be fresh after an allowed clock rollback.
  defp prune_claims(now, skew) do
    case latest_recorded_at() do
      {:ok, latest} when is_integer(latest) and latest > now + skew ->
        {:error, :clock_unreliable}

      {:ok, _} ->
        cutoff = now - skew
        Repo.delete_all(from(u in AssertionUse, where: u.expires_at < ^cutoff))
        :ok

      error ->
        error
    end
  end

  @doc """
  Consumes a router delivery once, without admitting the assertion twice.
  It must be the exact assertion that forward_auth recorded, signature
  included, even if the signer reused an ID. Only the replay table is mutable.
  """
  def take_delivery(assertion, sequence) do
    admitted =
      from(e in Entry,
        where: e.sequence == ^sequence and e.kind == "routed_request",
        where: fragment("json_extract(?, '$.assertion_sha256')", e.metadata) == ^assertion.sha256,
        select: e.sequence
      )

    pending =
      from(u in AssertionUse,
        where: u.gateway == ^assertion.gateway and u.assertion_id == ^assertion.id,
        where: u.delivered == 0 and u.journal_sequence in subquery(admitted)
      )

    case Repo.update_all(pending, set: [delivered: 1]) do
      {1, _} -> :ok
      _ -> {:error, :assertion_replayed}
    end
  rescue
    exception -> unreadable(exception)
  end

  @doc false
  # An entry that ExOS writes about the journal itself.
  def maintenance(metadata) do
    host =
      case Keys.current() do
        {:ok, seed} -> seed.host_id
        _ -> nil
      end

    %{kind: "journal", target: host, principal: "system:exos", metadata: metadata}
  end

  @doc """
  Appends content from the spool as part of a larger write owned by the journal writer.
  The reader key can have changed since it was sealed. Its bytes are already durable and
  cannot be sealed again, so an earlier key is accepted and journaled first if it never was.
  """
  def append_spooled(%{content: %Content{key_id: key_id}} = attrs, now) do
    if self() == Process.whereis(Writer) and Repo.in_transaction?() do
      with {:ok, _} <- record_spooled_key(key_id, attrs.target, now),
           do: insert_content(attrs, now)
    else
      {:error, :journal_unavailable}
    end
  end

  defp record_spooled_key(key_id, host, now) do
    journaled =
      Repo.exists?(
        where(reader_keys(), [e], fragment("json_extract(?, '$.key_id')", e.metadata) == ^key_id)
      )

    if journaled or Cut.reader_key() == key_id do
      {:ok, :known}
    else
      # The current key stays the last one journaled.
      with {:ok, _} <- insert_reader_key(host, key_id, last_reader_key(), now),
           do: record_current_key(now)
    end
  end

  defp record_current_key(now) do
    case Keys.current() do
      {:ok, seed} -> record_reader_key(seed, now)
      _ -> {:ok, :unknown}
    end
  end

  @doc "The time of the latest entry, used as a persisted clock high-water mark."
  @spec latest_recorded_at() :: {:ok, integer() | nil} | {:error, :journal_unavailable}
  def latest_recorded_at do
    {:ok, Repo.one(from(e in Entry, select: max(e.recorded_at)))}
  rescue
    exception -> unreadable(exception)
  end

  @doc """
  Recomputes the hash and link of every retained entry. Returns the last sequence or
  the first bad one.
  """
  @spec verify_chain() :: {:ok, non_neg_integer()} | {:error, {:broken_at, pos_integer()}}
  def verify_chain do
    with {:ok, {sequence, _}} <- verified_tip({0, @genesis}), do: {:ok, sequence}
  end

  # A tip that a later cut removed was verified when it was cut.
  @doc false
  def verified_tip(tip, base \\ &Cut.current/0) do
    Repo.transaction(
      fn ->
        {sequence, hash} = start(tip, base.())
        entries = from(e in Entry, where: e.sequence > ^sequence, order_by: e.sequence)
        verify_segment(Repo.stream(entries, max_rows: 256), sequence, hash)
      end,
      mode: :deferred,
      timeout: :infinity
    )
  end

  defp start({sequence, _}, %Cut{sequence: cut, entry_hash: hash}) when sequence < cut,
    do: {cut, hash}

  defp start({sequence, hash} = tip, %Cut{sequence: sequence, entry_hash: hash}), do: tip

  defp start({sequence, hash} = tip, _) do
    entry = Repo.get(Entry, sequence)

    if entry && entry.entry_hash == hash && valid?(entry),
      do: tip,
      else: Repo.rollback({:broken_at, sequence})
  end

  # A signer can race ordinary appends between its read snapshot and the
  # writer lock. Bound that catch-up and refuse if we cannot reach the tip.
  @doc false
  def catch_up!({sequence, hash}) do
    entries =
      Repo.all(from e in Entry, where: e.sequence > ^sequence, order_by: e.sequence, limit: 65)

    if length(entries) > 64, do: Repo.rollback(:journal_unavailable)
    {^sequence, ^hash} = start({sequence, hash}, Cut.current())
    verify_segment(entries, sequence, hash)
  end

  @doc false
  def valid?(entry) do
    match?({:ok, _}, CanonicalJSON.decode_canonical(entry.metadata)) and
      entry.entry_hash == hash(entry)
  end

  defp verify_segment(entries, sequence, hash),
    do: Enum.reduce(entries, {sequence, hash}, &follow!/2)

  # Verifies one entry against the link before it, inside a transaction.
  @doc false
  def follow!(entry, {last, previous}) do
    if entry.sequence == last + 1 and entry.previous_hash == previous and valid?(entry),
      do: {entry.sequence, entry.entry_hash},
      else: Repo.rollback({:broken_at, entry.sequence})
  end

  @doc "Decodes an entry's metadata."
  @spec metadata(Entry.t()) :: map()
  def metadata(%Entry{metadata: metadata}), do: Jason.decode!(metadata)

  @doc false
  def hash(%Entry{} = entry), do: document_hash(document(entry))

  def document(%Entry{} = entry) do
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
    |> Map.put("namespace", entry.namespace)
  end

  def document_hash(document) do
    :crypto.hash(:sha256, @domain <> CanonicalJSON.encode!(document))
    |> Base.encode16(case: :lower)
  end

  defp insert_entry(%{content: %Content{} = content} = attrs, now) do
    with {:ok, seed} <- sealed_to_current(content),
         {:ok, _} <- record_reader_key(seed, now),
         do: insert_content(attrs, now)
  end

  defp insert_entry(attrs, now), do: insert_row(attrs, now)

  defp insert_content(%{content: content} = attrs, now) do
    metadata = Map.put(attrs[:metadata] || %{}, "content", Content.reference(content))
    attrs = Map.merge(attrs, %{metadata: metadata, content_sha256: Content.digest(content)})

    with {:ok, entry} <- insert_row(attrs, now),
         {:ok, _} <- Repo.insert(%{content | journal_sequence: entry.sequence}) do
      # As for the entry itself, never report content that was not stored.
      true = Repo.get!(Content, content.id).sealed == content.sealed
      {:ok, entry}
    end
  end

  # Checked inside the writer, so content sealed just before a rotation cannot be
  # journaled after it.
  defp sealed_to_current(%Content{key_id: key_id}) do
    case Keys.current() do
      {:ok, %Seed{reader: %{key_id: ^key_id}} = seed} -> {:ok, seed}
      _ -> {:error, :reader_key_changed}
    end
  end

  defp record_reader_key(%Seed{reader: reader, host_id: host}, now) do
    key_id = reader && reader.key_id

    case last_reader_key() do
      ^key_id ->
        {:ok, :unchanged}

      previous ->
        insert_reader_key(host, key_id, previous, now)
    end
  end

  defp insert_reader_key(host, key_id, previous, now) do
    metadata =
      %{"event" => "reader_key", "key_id" => key_id, "previous_key_id" => previous}
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    attrs = %{kind: "policy", target: host, principal: "system:exos", metadata: metadata}
    insert_row(attrs, now)
  end

  defp reader_keys do
    from(e in Entry,
      where: e.kind == "policy",
      where: fragment("json_extract(?, '$.event')", e.metadata) == "reader_key"
    )
  end

  defp last_reader_key do
    case Repo.one(from(e in reader_keys(), order_by: [desc: e.sequence], limit: 1)) do
      nil -> Cut.reader_key()
      entry -> metadata(entry)["key_id"]
    end
  end

  defp insert_row(attrs, now) do
    with {:ok, metadata} <- CanonicalJSON.encode(Map.get(attrs, :metadata, %{})) do
      # The check sees what is stored, where every key is a string.
      case Namespace.check(Map.put(attrs, :metadata, Jason.decode!(metadata))) do
        :ok ->
          chain(attrs, metadata, now)

        {:error, reason} ->
          # The name itself can be anything that a caller sent.
          Logger.error("Journal entry of the kind #{attrs.kind} refused: #{reason}")
          {:error, :journal_unavailable}
      end
    end
  end

  defp chain(attrs, metadata, now) do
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

    entry = %Entry{
      sequence: sequence,
      recorded_at: now,
      kind: Map.fetch!(attrs, :kind),
      target: attrs[:target],
      namespace: attrs[:namespace],
      principal: attrs[:principal],
      gateway: attrs[:gateway],
      metadata: metadata,
      content_sha256: attrs[:content_sha256],
      previous_hash: previous_hash
    }

    persisted = %{entry | entry_hash: hash(entry)}

    # Policy changes name namespaces and principals that must stay out of the debug log.
    opts = if entry.kind == "policy" and entry.namespace != nil, do: [log: false], else: []

    with {:ok, inserted} <- Repo.insert(persisted, opts) do
      # An SQLite BEFORE INSERT trigger can silently ignore a write.
      # Never return a receipt or signature for a missing journal row.
      ^inserted = Repo.get!(Entry, sequence)
      {:ok, inserted}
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

    Repo.exists?(query) or Cut.refused?(gateway, id, code)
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

  # Only the type, because a message can quote statement parameters.
  defp unreadable(exception) do
    Logger.error("Journal access failed with #{inspect(exception.__struct__)}")
    {:error, :journal_unavailable}
  end

  defp now, do: System.os_time(:millisecond)
end
