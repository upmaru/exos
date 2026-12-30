defmodule ExOS.Journal.Cut do
  @moduledoc """
  Removes a verified prefix of the journal and keeps the rest verifiable.

  `propose/3` signs a manifest that binds the host, the cut sequence, the hash of the
  entry there and the snapshot digest of `ExOS.Journal.Marker`. A gateway checks it
  against history it witnessed (`ExOS.Journal.Checkpoint.verify_cut/6`), saves it and
  signs an acknowledgement. Only then does `prune/4` remove the entries, in the same
  transaction as the `journal` entry that records it. The manifest and the
  acknowledgement stay in `journal_cuts`, and the first retained entry links to the
  cut hash.

  A cut never separates entries that belong together, and never includes an execution
  or a local call that is unfinished or indeterminate. One whose outcome was corrected
  later can go with that correction. A cut also never includes an admission whose request
  could still be delivered. What it may include by age is the caller's decision.

  The entry of an active normal can go, because its marker keeps it. Nobody can check that
  entry against the ones before it afterwards. So there is no cut while the entries of the
  normals and their rows do not fit together.
  """

  use ExOS.Schema

  import Ecto.Query

  alias ExOS.{CanonicalJSON, Journal, Repo}
  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.{AssertionUse, Checkpoint, Content, Entry, Marker, Writer}
  alias ExOS.Normals.{Normal, Projection}

  @genesis String.duplicate("0", 64)
  @maintenance [start_within: 5_000, timeout: 600_000]
  @references ~w(admission_sequence intent_sequence request_sequence decision_sequence source_sequence)

  schema "journal_cuts" do
    field(:sequence, :integer)
    field(:entry_hash, :string)
    field(:snapshot_sha256, :string)
    field(:manifest, :string)
    field(:acknowledgement, :string)
  end

  @type t :: %__MODULE__{}

  @doc "The state before any cut: the chain and the snapshot digest both start from zeros."
  def genesis, do: %__MODULE__{sequence: 0, entry_hash: @genesis, snapshot_sha256: @genesis}

  @doc "The latest cut, where the retained chain starts."
  @spec current() :: t()
  def current,
    do: Repo.one(from c in __MODULE__, order_by: [desc: c.sequence], limit: 1) || genesis()

  @doc """
  Signs a manifest for the largest possible cut at or before `through`. It changes
  nothing. `:no_eligible_cut` means that every entry must stay.
  """
  @spec propose(String.t(), term(), pos_integer()) ::
          {:ok, map()} | {:error, :no_eligible_cut | :journal_unavailable | term()}
  def propose(host, key, through) do
    with {:ok, cut} <- snapshot(&boundary(through, &1)) do
      Checkpoint.sign_manifest(host, key, Map.take(cut, [:sequence, :entry_hash, :digest]))
    end
  rescue
    _ -> {:error, :journal_unavailable}
  end

  @doc """
  Removes the entries that `manifest` covers. `public` is the host's own checkpoint
  key and `acknowledgement` the signature of a currently provisioned gateway key over
  the same manifest. The prefix is verified again and must still give the same digest.
  """
  @spec prune(String.t(), binary(), map(), map()) :: {:ok, Entry.t()} | {:error, term()}
  def prune(host, public, manifest, acknowledgement) do
    with {:ok, sequence, hash, digest} <- Checkpoint.verify_manifest(host, public, manifest),
         :ok <- acknowledged(manifest, acknowledgement),
         {:ok, cut} <- snapshot(&exact(sequence, &1)),
         true <- (cut.entry_hash == hash and cut.digest == digest) || {:error, :snapshot_mismatch} do
      Writer.run(fn -> commit(host, cut, manifest, acknowledgement) end, @maintenance)
    end
  rescue
    _ -> {:error, :journal_unavailable}
  end

  @doc """
  Checks the retained evidence against the chain before anything relies on it: the
  markers must give the digest the gateway acknowledged, and the retained entries
  must record the same cut. Runs after the chain itself is verified.
  """
  @spec verify(t()) :: :ok | {:error, :snapshot_mismatch}
  def verify(%__MODULE__{sequence: 0}) do
    if Repo.exists?(Marker), do: {:error, :snapshot_mismatch}, else: :ok
  end

  def verify(%__MODULE__{} = cut) do
    digest = markers(genesis())

    recorded =
      from e in Entry,
        where: e.kind == "journal" and e.sequence > ^cut.sequence,
        where: fragment("json_extract(?, '$.event')", e.metadata) == "entries_pruned",
        where: fragment("json_extract(?, '$.through')", e.metadata) == ^cut.sequence,
        select: e.metadata

    with ^digest <- cut.snapshot_sha256,
         [metadata] <- Repo.all(recorded),
         true <- Jason.decode!(metadata) == record(cut.sequence, cut.entry_hash, digest) do
      :ok
    else
      _ -> {:error, :snapshot_mismatch}
    end
  end

  @doc "Whether a removed receipt used this dispatch ID."
  @spec dispatched?(String.t(), String.t()) :: boolean()
  def dispatched?(gateway, dispatch_id) do
    Repo.exists?(
      from m in Marker,
        where: m.kind == "dispatch" and m.gateway == ^gateway and m.key == ^dispatch_id
    )
  end

  @doc "Whether a removed entry already recorded this refusal."
  @spec refused?(String.t(), String.t(), String.t()) :: boolean()
  def refused?(gateway, assertion_id, code) do
    Repo.exists?(
      from m in Marker,
        where: m.kind == "refusal" and m.gateway == ^gateway,
        where: m.key == ^assertion_id and m.code == ^code
    )
  end

  @doc "The reader key at the latest cut. Nil if none was provisioned then."
  @spec reader_key() :: String.t() | nil
  def reader_key do
    Repo.one(
      from m in Marker,
        where: m.kind == "reader_key",
        order_by: [desc: m.sequence],
        limit: 1,
        select: m.key
    )
  end

  defp acknowledged(manifest, %{"gateway" => gateway, "key_id" => key_id} = acknowledgement) do
    with {:ok, %Seed{} = seed} <- Keys.current(),
         {:ok, key} <- Seed.key(seed, gateway, key_id),
         true <- Seed.Key.valid_at?(key, System.os_time(:millisecond)),
         :ok <- Checkpoint.verify_acknowledgement(key.public_key, manifest, acknowledgement) do
      :ok
    else
      _ -> {:error, :invalid_acknowledgement}
    end
  end

  defp acknowledged(_, _), do: {:error, :invalid_acknowledgement}

  # Reading a long prefix takes a while. Do it on a deferred snapshot, so that the
  # writer only removes rows. `seen` is the last entry this pass took into account.
  defp snapshot(choose) do
    Repo.transaction(
      fn ->
        base = current()
        seen = Repo.aggregate(Entry, :max, :sequence) || 0
        :ok = Projection.restore(:verify)

        case choose.(%{base: base.sequence, seen: seen}) do
          {:ok, sequence} -> fold(base, sequence) |> Map.merge(%{base: base.sequence, seen: seen})
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      mode: :deferred,
      timeout: :infinity
    )
  end

  defp fold(base, sequence) do
    entries =
      from e in Entry,
        where: e.sequence > ^base.sequence and e.sequence <= ^sequence,
        order_by: e.sequence

    {{^sequence, hash}, markers} =
      entries
      |> Repo.stream(max_rows: 256)
      |> Enum.reduce({{base.sequence, base.entry_hash}, []}, fn entry, {link, markers} ->
        link = Journal.follow!(entry, link)
        marker = Marker.from_document(Journal.document(entry))
        {link, if(marker, do: [marker | markers], else: markers)}
      end)

    markers = markers |> Enum.reverse() |> Marker.kept()
    digest = Enum.reduce(markers, base.snapshot_sha256, &Marker.digest/2)
    %{sequence: sequence, entry_hash: hash, digest: digest, markers: markers}
  end

  defp exact(sequence, state) do
    case boundary(sequence, state) do
      {:ok, ^sequence} -> {:ok, sequence}
      _ -> {:error, :no_eligible_cut}
    end
  end

  # Lower the cut until nothing before it is open, still has sealed content or is
  # linked to an entry after it. Each step moves below the earliest such entry.
  defp boundary(through, %{base: base, seen: seen}),
    do: lower(min(through, seen), seen, base)

  defp lower(cut, _, base) when cut <= base, do: {:error, :no_eligible_cut}

  # Entries after `checked` named nothing below it, or the cut would be lower.
  defp lower(cut, checked, base) do
    case Enum.min([referenced(cut, cut, checked) | blocked(cut, base)]) do
      first when is_integer(first) -> lower(first - 1, cut, base)
      nil -> {:ok, cut}
    end
  end

  # The earliest entry at or before `cut` that an entry in `(first, last]` names.
  defp referenced(cut, first, last) do
    keys = Enum.map_join(@references, ", ", &"('$.#{&1}')")

    one(
      """
      SELECT min(json_extract(e.metadata, r.column1))
      FROM journal_entries AS e, (VALUES #{keys}) AS r
      WHERE e.sequence > ?1 AND e.sequence <= ?2 AND json_extract(e.metadata, r.column1) <= ?3
      """,
      [first, last, cut]
    )
  end

  defp blocked(cut, base) do
    shared =
      for key <- ~w(execution_id approval_id) do
        one(
          """
          SELECT min(e.sequence) FROM journal_entries AS e
          WHERE e.sequence > ?2 AND e.sequence <= ?1
          AND json_extract(e.metadata, '$.#{key}') IS NOT NULL AND EXISTS (
            SELECT 1 FROM journal_entries AS later WHERE later.sequence > ?1
            AND json_extract(later.metadata, '$.#{key}') = json_extract(e.metadata, '$.#{key}'))
          """,
          [cut, base]
        )
      end

    unfinished =
      one(
        """
        SELECT min(e.sequence) FROM journal_entries AS e
        WHERE e.kind = 'execution_recorded' AND e.sequence > ?2 AND e.sequence <= ?1 AND NOT EXISTS (
          SELECT 1 FROM journal_entries AS last
          WHERE json_extract(last.metadata, '$.execution_id') = json_extract(e.metadata, '$.execution_id')
          AND (last.kind IN ('execution_not_submitted', 'capability_denied', 'capability_reconciled') OR (
            last.kind = 'capability_outcome'
            AND json_extract(last.metadata, '$.code') <> 'indeterminate')))
        """,
        [cut, base]
      )

    # Unary + lets SQLite use the index on the JSON expression.
    unresolved =
      one(
        """
        SELECT min(e.sequence) FROM journal_entries AS e
        WHERE e.kind = 'capability_intent' AND e.sequence > ?2 AND e.sequence <= ?1 AND NOT EXISTS (
          SELECT 1 FROM journal_entries AS last WHERE last.kind = 'capability_outcome'
          AND json_extract(last.metadata, '$.intent_sequence') = +e.sequence
          AND json_extract(last.metadata, '$.code') <> 'indeterminate')
        AND NOT EXISTS (
          SELECT 1 FROM journal_entries AS late WHERE late.kind = 'capability_reconciled'
          AND json_extract(late.metadata, '$.intent_sequence') = +e.sequence)
        """,
        [cut, base]
      )

    pending =
      one(
        """
        SELECT min(sequence) FROM journal_entries
        WHERE kind = 'approval_requested' AND sequence > ?2 AND sequence <= ?1
        AND json_extract(metadata, '$.expires_at') > ?3
        """,
        [cut, base, System.os_time(:millisecond)]
      )

    # A delivery and an execution both need the admission. Neither is accepted once the
    # claim expired, and the skew covers the clock rollback that admission tolerates.
    skew = Application.fetch_env!(:exos, ExOS.Admission) |> Keyword.fetch!(:skew_ms)

    admitted =
      Repo.one(
        from u in AssertionUse,
          where: u.journal_sequence > ^base and u.journal_sequence <= ^cut,
          where: u.expires_at >= ^(System.os_time(:millisecond) - skew),
          select: min(u.journal_sequence)
      )

    sealed =
      Repo.one(
        from c in Content, where: c.journal_sequence <= ^cut, select: min(c.journal_sequence)
      )

    [unfinished, unresolved, pending, admitted, sealed | shared]
  end

  defp one(sql, parameters) do
    %{rows: [[value]]} = Repo.query!(sql, parameters)
    value
  end

  defp commit(host, cut, manifest, acknowledgement) do
    now = System.os_time(:millisecond)
    tip = Repo.aggregate(Entry, :max, :sequence)

    # Nothing before the cut can change. Only the base and new links can.
    base = current()

    if base.sequence == cut.base and is_nil(referenced(cut.sequence, cut.seen, tip)) do
      attrs = %{
        kind: "journal",
        target: host,
        principal: "system:exos",
        metadata: record(cut.sequence, cut.entry_hash, cut.digest)
      }

      with {:ok, entry} <- Journal.append_in_transaction(attrs, now) do
        remove(cut, base, manifest, acknowledgement)
        {:ok, entry}
      end
    else
      {:error, :journal_unavailable}
    end
  end

  # The triggers refuse a marker without its entry, and refuse to remove an entry
  # that no recorded cut covers.
  defp remove(cut, base, manifest, acknowledgement) do
    Repo.insert!(%__MODULE__{
      sequence: cut.sequence,
      entry_hash: cut.entry_hash,
      snapshot_sha256: cut.digest,
      manifest: CanonicalJSON.encode!(manifest),
      acknowledgement: CanonicalJSON.encode!(acknowledgement)
    })

    Enum.each(cut.markers, &Repo.insert!/1)
    true = markers(base) == cut.digest
    Repo.delete_all(from a in Approval, where: a.request_sequence <= ^cut.sequence)
    Repo.delete_all(from x in Execution, where: x.journal_sequence <= ^cut.sequence)
    # An active normal stays. Its marker has its entry.
    Repo.delete_all(from n in Normal, where: n.ended_sequence <= ^cut.sequence)
    count = cut.sequence - cut.base
    {^count, _} = Repo.delete_all(from e in Entry, where: e.sequence <= ^cut.sequence)
    :ok
  end

  # The digest of the stored markers, continued from an earlier cut.
  defp markers(from) do
    from(m in Marker, where: m.sequence > ^from.sequence, order_by: m.sequence)
    |> Repo.stream(max_rows: 256)
    |> Enum.reduce(from.snapshot_sha256, &Marker.digest/2)
  end

  defp record(sequence, hash, digest) do
    %{
      "event" => "entries_pruned",
      "through" => sequence,
      "entry_hash" => hash,
      "snapshot_sha256" => digest
    }
  end
end
