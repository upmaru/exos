defmodule ExOS.JournalFixtures do
  @moduledoc "The gateway's side of checkpoints and cuts, and journal rows without a caller."

  import Ecto.Query

  alias ExOS.{CanonicalJSON, GatewayFixtures, Journal, Repo, UUIDv7}
  alias ExOS.Journal.{AssertionUse, Checkpoint, Content, Cut, Entry, Replay}
  alias Teals.MLDSA65

  @digest String.duplicate("a", 64)

  @doc "All entry documents after `cursor`, as a complete chain view returns them."
  def documents(cursor \\ 0) do
    from(e in Entry, where: e.sequence > ^cursor, order_by: e.sequence)
    |> Repo.all()
    |> Enum.map(&Map.put(Journal.document(&1), "entry_hash", &1.entry_hash))
  end

  @doc "Signs `fields` as the holder of `key` would, whatever they say."
  def sign(fields, key, domain) do
    {:ok, sig} = MLDSA65.sign(key, domain <> <<0>> <> CanonicalJSON.encode!(fields))
    Map.put(fields, "signature", Base.url_encode64(sig, padding: false))
  end

  @doc "The acknowledgement gateway `macus` signs with its key `k1`."
  def acknowledge(manifest, key, overrides \\ %{}) do
    manifest
    |> Map.delete("signature")
    |> Map.merge(%{"gateway" => "macus", "key_id" => "k1"})
    |> Map.merge(overrides)
    |> sign(key, "exos-journal-retention-ack/1")
  end

  @doc "Runs a whole cut: propose, verify as the gateway, acknowledge and prune."
  def cut!(host, {public, key}, gateway_key, through, previous \\ nil) do
    {:ok, saved} = Checkpoint.issue(host, key)
    {:ok, manifest} = Cut.propose(host, key, through)
    from = if previous, do: previous["sequence"], else: 0
    entries = Enum.take_while(documents(from), &(&1["sequence"] <= saved["sequence"]))
    :ok = Checkpoint.verify_cut(host, public, saved, previous, manifest, entries)
    {:ok, entry} = Cut.prune(host, public, manifest, acknowledge(manifest, gateway_key))
    %{manifest: manifest, saved: saved, entry: entry}
  end

  @doc """
  Appends an entry of gateway `macus` and its principal `agent`, with sealed `text`. It has
  the namespace of what it is about. A governed write is in `agents`.
  """
  def append(kind, metadata, now, text \\ nil),
    do: append_about(namespace(metadata), kind, metadata, now, text)

  @doc "The namespace of the execution or approval that the metadata names."
  def namespace(%{"governed" => "write"}), do: "agents"

  def namespace(metadata) do
    id = metadata["execution_id"] || metadata["approval_id"] || ""

    Repo.one(
      from e in Entry,
        where: fragment("? ->> 'execution_id'", e.metadata) == ^id,
        or_where: fragment("? ->> 'approval_id'", e.metadata) == ^id,
        order_by: e.sequence,
        limit: 1,
        select: e.namespace
    )
  end

  defp append_about(namespace, kind, metadata, now, text) do
    attrs = %{kind: kind, metadata: metadata, target: GatewayFixtures.host_id()}
    attrs = Map.merge(attrs, %{principal: "agent", gateway: "macus", namespace: namespace})

    attrs =
      if text do
        {:ok, content} = Content.seal(text)
        Map.put(attrs, :content, content)
      else
        attrs
      end

    {:ok, entry} = Journal.append(attrs, now: now)
    entry
  end

  @doc """
  One execution with sealed content on its request and on a result. `stages` are
  `:intent`, or `{:intent, more_metadata}`, and an outcome code, as far as it got.
  Returns its ID.
  """
  def execution(dispatch, now, stages, deadline \\ 300, more \\ %{}) do
    id = append_execution(dispatch, now, stages, deadline, more)
    {:ok, _} = Replay.rebuild()
    id
  end

  defp append_execution(dispatch, now, stages, deadline, more) do
    body = %{"sha256" => @digest}
    route = %{"method" => "POST", "route" => "context:executions", "body" => body}
    admission = append("routed_request", route, now)
    ids = %{"execution_id" => UUIDv7.generate(), "step_id" => "step"}
    operation = %{"operation_id" => "read", "contract_version" => "1"}
    text = "request " <> dispatch
    append_about(namespace(more), "request", Map.merge(ids, operation), now, text)

    receipt = %{
      "admission_sequence" => admission.sequence,
      "dispatch_id" => dispatch,
      "request_sha256" => @digest,
      "deadline" => deadline
    }

    receipt = Map.merge(receipt, more)
    append("execution_recorded", ids |> Map.merge(operation) |> Map.merge(receipt), now)

    Enum.each(stages, fn
      :intent ->
        append("capability_intent", Map.merge(ids, operation), now)

      {:intent, more} ->
        append("capability_intent", ids |> Map.merge(operation) |> Map.merge(more), now)

      code ->
        outcome = Map.merge(ids, %{"intent_sequence" => tip(), "code" => code})
        append("capability_outcome", outcome, now, if(code == "ok", do: "result " <> dispatch))
    end)

    ids["execution_id"]
  end

  @doc "Appends an entry of `who` that is about a namespace of `target`, or about none."
  def append_in(who, namespace, kind, metadata, target \\ GatewayFixtures.host_id()) do
    attrs = %{kind: kind, target: target, principal: who, gateway: "macus"}
    attrs = Map.merge(attrs, %{namespace: namespace, metadata: metadata})
    {:ok, entry} = Journal.append(attrs, now: System.os_time(:millisecond))
    entry
  end

  @doc """
  The entries of an execution of `who` in a namespace: a read that worked, or with `:waits`
  a governed write that waits for its decision. Returns its ID. The rows need
  `Replay.rebuild/0`.
  """
  def execution_in(who, namespace, how \\ :ends, target \\ GatewayFixtures.host_id()) do
    id = UUIDv7.generate()
    now = System.os_time(:millisecond)
    body = %{"sha256" => @digest}
    route = %{"method" => "POST", "route" => "context:executions", "body" => body}
    admission = append_in(who, nil, "routed_request", route, target)
    ids = %{"execution_id" => id, "step_id" => "step"}
    step = Map.merge(ids, %{"operation_id" => "thing", "contract_version" => "1"})

    receipt = %{
      "admission_sequence" => admission.sequence,
      "dispatch_id" => id,
      "request_sha256" => @digest,
      "deadline" => now + 60_000
    }

    receipt = if how == :waits, do: Map.put(receipt, "governed", "write"), else: receipt
    append_in(who, namespace, "execution_recorded", Map.merge(step, receipt), target)

    if how == :waits do
      times = %{"issued_at" => now, "expires_at" => now + 60_000}
      request = Map.merge(times, %{"approval_id" => id, "plan_sha256" => @digest})
      append_in(who, namespace, "approval_requested", Map.merge(step, request), target)
    else
      intent = append_in(who, namespace, "capability_intent", step, target)
      outcome = Map.merge(ids, %{"intent_sequence" => intent.sequence, "code" => "ok"})
      append_in(who, namespace, "capability_outcome", outcome, target)
    end

    id
  end

  @doc "A governed create that was admitted now. `more` is what its intent says as well."
  def admitted_create(more) do
    [id] = admitted_creates(1, more)
    id
  end

  @doc "As many of them, oldest first."
  def admitted_creates(count, more) do
    ids = for _ <- 1..count, do: append_create(more)
    {:ok, _} = Replay.rebuild()
    ids
  end

  defp append_create(more) do
    now = System.os_time(:millisecond)

    step = %{
      "step_id" => "create",
      "operation_id" => "incus_instance_create",
      "contract_version" => "1"
    }

    more = Map.merge(step, more)
    write = Map.put(step, "governed", "write")
    id = append_execution("d" <> UUIDv7.generate(), now, [], now + 60_000, write)
    ids = Map.merge(step, %{"execution_id" => id, "correlation_id" => id})

    request = %{
      "approval_id" => id,
      "plan_sha256" => @digest,
      "issued_at" => now,
      "expires_at" => now + 60_000
    }

    append("approval_requested", Map.merge(ids, request), now)
    append("capability_intent", Map.merge(ids, more), now)
    id
  end

  @doc """
  A governed write that a provider's backend took, as `operation-1`, and whose end was not
  known at `now`. The ID of the write is also its correlation ID. `later` is when its provider could say
  that it had worked, or `nil`.
  """
  def uncertain(dispatch, now, later \\ nil) do
    id = execution(dispatch, now, [], now + 1, %{"governed" => "write"})
    ids = %{"execution_id" => id, "step_id" => "step"}
    ids = Map.put(ids, "correlation_id", id)
    metadata = Map.merge(ids, %{"operation_id" => "read", "contract_version" => "1"})

    request = %{
      "approval_id" => id,
      "plan_sha256" => @digest,
      "issued_at" => now,
      "expires_at" => now + 1
    }

    append("approval_requested", Map.merge(metadata, request), now)
    intent = append("capability_intent", metadata, now)
    native = %{"intent_sequence" => intent.sequence, "native_operation_id" => "operation-1"}
    accepted = Map.merge(ids, native)
    append("capability_accepted", accepted, now)
    outcome = Map.put(accepted, "code", "indeterminate")
    lost = append("capability_outcome", outcome, now)

    if later do
      correction = Map.merge(outcome, %{"outcome_sequence" => lost.sequence, "code" => "ok"})
      append("capability_reconciled", correction, later, "late " <> dispatch)
    end

    {:ok, _} = Replay.rebuild()
    id
  end

  def tip, do: Repo.aggregate(Entry, :max, :sequence)

  @doc "Ends the replay window of every admitted request, as time would."
  def expire_claims, do: Repo.update_all(AssertionUse, set: [expires_at: 0])

  @doc "Runs `fun` while SQLite refuses every write and still answers reads."
  def unwritable(fun) do
    Repo.query!("PRAGMA query_only = 1")
    fun.()
  after
    Repo.query!("PRAGMA query_only = 0")
  end

  @doc "Deletes sealed bytes as storage loss or retention would."
  def drop_contents do
    %{rows: [[ddl]]} =
      Repo.query!("SELECT sql FROM sqlite_master WHERE name = 'journal_contents_no_delete'")

    Repo.query!("DROP TRIGGER journal_contents_no_delete")
    Repo.query!("DELETE FROM journal_contents")
    Repo.query!(ddl)
  end
end
