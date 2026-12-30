defmodule ExOS.Journal.CutTest do
  @moduledoc "Removing a verified prefix, as the host and as the gateway that must agree to it."
  use ExOS.DataCase

  import ExOS.JournalFixtures

  alias ExOS.{Admission, Executions, Journal, UUIDv7}
  alias ExOS.Capability.Approval
  alias ExOS.Executions.{Events, Execution}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{AssertionUse, Checkpoint, Content, Cut, Entry, Marker}
  alias ExOS.Journal.{Projection, Reader, Replay}

  @actor %{principal: "agent", gateway: "macus"}
  @digest String.duplicate("a", 64)

  setup do
    {gateway_public, gateway_key} = keypair()
    :ok = Keys.put(seed(gateway_public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    :ok = Journal.sync_reader_key()
    {:ok, host: keypair(), gateway: gateway_key, gateway_public: gateway_public}
  end

  defp append(kind, metadata) do
    attrs = Map.merge(@actor, %{kind: kind, target: host_id(), metadata: metadata})
    {:ok, entry} = attrs |> Map.put(:namespace, namespace(metadata)) |> Journal.append()
    entry
  end

  defp execution(dispatch, steps) do
    admission =
      append("routed_request", %{
        "method" => "POST",
        "route" => "context:executions",
        "body" => %{"sha256" => @digest}
      })

    ids = %{"execution_id" => UUIDv7.generate(), "step_id" => "step"}
    operation = %{"operation_id" => "read", "contract_version" => "1"}

    append(
      "execution_recorded",
      Enum.reduce([ids, operation], &Map.merge/2)
      |> Map.merge(%{
        "admission_sequence" => admission.sequence,
        "dispatch_id" => dispatch,
        "request_sha256" => @digest,
        "deadline" => 300
      })
    )

    for step <- steps do
      case step do
        :intent ->
          append("capability_intent", Map.merge(ids, operation))

        :expired ->
          append("execution_not_submitted", Map.put(ids, "deadline", 300))

        code ->
          append(
            "capability_outcome",
            Map.merge(ids, %{"intent_sequence" => tip(), "code" => code})
          )
      end
    end

    {:ok, _} = Replay.rebuild()
    ids["execution_id"]
  end

  defp propose({_, key}, through), do: Cut.propose(host_id(), key, through)

  describe "a verified cut" do
    test "keeps the chain, the used keys and every later proof verifiable", %{
      host: {public, key} = host,
      gateway: gateway
    } do
      refusal = Map.merge(@actor, %{target: host_id(), metadata: %{"assertion_id" => "a"}})
      refusal = put_in(refusal, [:metadata, "code"], "wrong_target")
      {:ok, %Entry{}} = Journal.refuse(refusal, [])
      old = execution("first", [:intent, "ok"])
      through = tip()
      kept = execution("second", [:expired])
      record = Repo.get!(Execution, kept)

      %{manifest: manifest, saved: saved, entry: pruned} = cut!(host_id(), host, gateway, through)

      assert manifest["sequence"] == through
      assert Repo.aggregate(Entry, :min, :sequence) == through + 1
      assert Repo.get!(Entry, through + 1).previous_hash == manifest["entry_hash"]

      assert Journal.metadata(pruned) == %{
               "event" => "entries_pruned",
               "through" => through,
               "entry_hash" => manifest["entry_hash"],
               "snapshot_sha256" => manifest["snapshot_sha256"]
             }

      # The host: chain, startup replay and rebuild from the retained entries.
      assert Journal.verify_chain() == {:ok, pruned.sequence}
      assert Replay.verify() == {:ok, pruned.sequence}
      Repo.delete_all(Execution)
      assert Replay.rebuild() == {:ok, pruned.sequence}
      assert Repo.all(Execution) == [record]

      # What the removed entries still have to prevent.
      assert is_nil(Repo.get(Execution, old))
      assert Projection.dispatch("macus", "first") == :expired
      assert is_nil(Projection.dispatch("other", "first"))
      assert Journal.refuse(refusal, []) == {:ok, :duplicate}
      assert Journal.sync_reader_key() == :ok
      assert tip() == pruned.sequence

      # The gateway: from its saved checkpoint, and from the manifest it accepted.
      {:ok, next} = Checkpoint.issue(host_id(), key, saved)
      later = documents(saved["sequence"])
      assert :ok = Checkpoint.advance(host_id(), public, saved, next, later)
      assert :ok = Checkpoint.advance(host_id(), public, manifest, next, documents())
    end

    test "is followed by another that needs only the entries since", %{
      host: {public, key} = host,
      gateway: gateway
    } do
      execution("first", [:expired])
      %{manifest: first} = cut!(host_id(), host, gateway, tip())
      execution("second", [:expired])
      {:ok, saved} = Checkpoint.issue(host_id(), key)
      {:ok, second} = propose(host, tip())
      entries = documents()

      assert :ok = Checkpoint.verify_cut(host_id(), public, saved, first, second, entries)

      assert {:error, :incomplete_proof} =
               Checkpoint.verify_cut(host_id(), public, saved, nil, second, entries)

      # The first cut is still in force, so its manifest cannot replace the second.
      assert {:ok, entry} = Cut.prune(host_id(), public, second, acknowledge(second, gateway))

      assert {:error, :no_eligible_cut} =
               Cut.prune(host_id(), public, first, acknowledge(first, gateway))

      assert {:error, :rollback} =
               Checkpoint.verify_cut(host_id(), public, saved, second, first, documents())

      assert Replay.verify() == {:ok, entry.sequence}
      assert Projection.dispatch("macus", "first") == :expired
      assert Projection.dispatch("macus", "second") == :expired
    end

    test "leaves a signer that last signed a removed entry able to continue", %{
      host: {_, key} = host,
      gateway: gateway
    } do
      {:ok, previous} = Checkpoint.issue(host_id(), key)
      cut!(host_id(), host, gateway, tip())
      assert {:ok, next} = Checkpoint.issue(host_id(), key, previous)
      assert next["sequence"] == tip()
    end

    test "does not send readers through the removed sequences", %{host: host, gateway: gateway} do
      for _ <- 1..200, do: append("policy", %{})
      id = execution("first", [:expired])
      through = tip()
      kept = execution("second", [:expired])
      a = %{principal: "agent", gateway: "macus", target: host_id(), scopes: ["executions.read"]}
      a = Map.merge(a, %{api_version: "1", generation: nil})
      previous = Application.fetch_env(:exos, Executions)
      grants = %{{"macus", "agent", host_id()} => %{read_own: true}}
      Application.put_env(:exos, Executions, grants)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:exos, Executions, value)
          :error -> Application.delete_env(:exos, Executions)
        end
      end)

      assert {:ok, %{entries: [], after: 64, more: true} = page} = Reader.page(a, 0)
      refute Map.has_key?(page, :pruned_through)
      cut!(host_id(), host, gateway, through)

      assert {:ok, %{pruned_through: ^through, more: false} = page} = Reader.page(a, 0)
      assert [%{"metadata" => %{"execution_id" => ^kept}} | _] = page.entries
      assert page.after == tip()
      assert {:ok, page} = Reader.page(a, through)
      refute Map.has_key?(page, :pruned_through)

      last = tip()

      for cursor <- [0, through - 1] do
        assert Events.page(a, "activity:" <> host_id(), cursor) == {:gap, through}
      end

      # A cut never splits an execution, so the stream of one has no gap.
      for {topic, cursor} <- [
            {"activity:" <> host_id(), through},
            {"activity:" <> host_id(), through + 1},
            {"executions:" <> kept, 0}
          ] do
        assert {:ok, %{events: events, after: ^last, more: false}} = Events.page(a, topic, cursor)

        assert Enum.map(events, fn {"execution", e} -> {e.execution_id, e.stage} end) ==
                 [{kept, "recorded"}, {kept, "not_submitted"}]
      end

      assert Events.page(a, "executions:" <> id, 0) == {:error, :execution_not_found}
    end

    test "is unverifiable history for a reader without the bridge", %{
      host: {public, key} = host,
      gateway: gateway
    } do
      {:ok, stale} = Checkpoint.issue(host_id(), key)
      execution("first", [:expired])
      %{manifest: manifest} = cut!(host_id(), host, gateway, tip())
      {:ok, next} = Checkpoint.issue(host_id(), key)

      for previous <- [nil, stale] do
        assert {:error, :incomplete_proof} =
                 Checkpoint.advance(host_id(), public, previous, next, documents())
      end

      # The host's own pruning record is part of what is offered, and proves nothing.
      assert Enum.any?(documents(), &(&1["metadata"]["event"] == "entries_pruned"))

      assert {:error, :unwitnessed_cut} =
               Checkpoint.verify_cut(host_id(), public, stale, nil, manifest, documents())
    end
  end

  describe "a gateway refuses to acknowledge" do
    setup %{host: {_, key} = host} do
      execution("first", [:expired])
      through = tip()
      execution("second", [:expired])
      {:ok, saved} = Checkpoint.issue(host_id(), key)
      {:ok, manifest} = propose(host, through)
      {:ok, saved: saved, manifest: manifest, entries: documents()}
    end

    test "a cut that its own history does not support", context do
      %{host: {public, key}, saved: saved, manifest: manifest, entries: entries} = context
      check = &Checkpoint.verify_cut(host_id(), public, saved, nil, &1, &2)
      forge = &(manifest |> Map.delete("signature") |> Map.merge(&1) |> sign(key, &2))
      domain = "exos-journal-retention/1"

      assert :ok = check.(manifest, entries)

      assert {:error, :divergent_history} =
               check.(forge.(%{"entry_hash" => @digest}, domain), entries)

      assert {:error, :snapshot_mismatch} =
               check.(forge.(%{"snapshot_sha256" => @digest}, domain), entries)

      beyond = forge.(%{"sequence" => saved["sequence"] + 1}, domain)
      assert {:error, :unwitnessed_cut} = check.(beyond, entries)

      for unsigned <- [
            forge.(%{}, "exos-journal-checkpoint/1"),
            %{manifest | "sequence" => 1},
            Map.delete(manifest, "signature"),
            saved
          ] do
        assert {:error, :invalid_manifest} = check.(unsigned, entries)
      end
    end

    test "a proof with missing, reordered or altered entries", context do
      %{host: {public, _}, saved: saved, manifest: manifest, entries: entries} = context
      check = &Checkpoint.verify_cut(host_id(), public, saved, nil, manifest, &1)
      [a, b | rest] = entries

      for incomplete <- [[], tl(entries), [a | rest], [b, a | rest], Enum.drop(entries, -1)] do
        assert {:error, :incomplete_proof} = check.(incomplete)
      end

      assert {:error, :invalid_proof} = check.([a, %{b | "principal" => "other"} | rest])
    end
  end

  describe "the host refuses to remove entries" do
    test "without an acknowledgement by a provisioned gateway key", %{
      host: {public, key} = host,
      gateway: gateway,
      gateway_public: gateway_public
    } do
      execution("first", [:expired])
      {:ok, manifest} = propose(host, tip())
      {:ok, other} = propose(host, tip() - 3)
      {_, stranger} = keypair()
      before = documents()

      for acknowledgement <- [
            %{},
            manifest,
            acknowledge(manifest, stranger),
            acknowledge(manifest, key),
            acknowledge(other, gateway),
            acknowledge(manifest, gateway, %{"key_id" => "k2"}),
            acknowledge(manifest, gateway, %{"note" => "extra"}),
            manifest
            |> Map.delete("signature")
            |> Map.merge(%{"gateway" => "macus", "key_id" => "k1"})
            |> sign(gateway, "exos-journal-retention/1")
          ] do
        assert {:error, :invalid_acknowledgement} =
                 Cut.prune(host_id(), public, manifest, acknowledgement)
      end

      # A key that has left its validity window can no longer agree to anything.
      acknowledgement = acknowledge(manifest, gateway)
      current = seed(gateway_public)
      :ok = Keys.put(put_in(current.keys[{"macus", "k1"}].not_after, 1))

      assert {:error, :invalid_acknowledgement} =
               Cut.prune(host_id(), public, manifest, acknowledgement)

      :ok = Keys.put(current)
      {stranger_public, _} = keypair()

      assert {:error, :invalid_manifest} =
               Cut.prune(host_id(), stranger_public, manifest, acknowledgement)

      assert documents() == before
      assert Repo.aggregate(Cut, :count) == 0
      assert {:ok, _} = Cut.prune(host_id(), public, manifest, acknowledgement)
    end

    test "whose snapshot is not the acknowledged one", %{host: {public, key}, gateway: gateway} do
      execution("first", [:expired])
      {:ok, manifest} = propose({public, key}, tip())

      forged =
        manifest
        |> Map.delete("signature")
        |> Map.put("snapshot_sha256", @digest)
        |> sign(key, "exos-journal-retention/1")

      assert {:error, :snapshot_mismatch} =
               Cut.prune(host_id(), public, forged, acknowledge(forged, gateway))

      assert Replay.verify() == {:ok, tip()}
    end

    for {name, steps} <- [
          recorded: [],
          running: [:intent],
          indeterminate: [:intent, "indeterminate"]
        ] do
      test "of an execution that is #{name}", %{host: host} do
        execution("finished", [:intent, "ok"])
        last = tip()
        execution("open", unquote(steps))
        append("policy", %{})
        # The admission stays with its execution.
        assert cut_at(host, tip()) == last
      end
    end

    test "of an indeterminate write, until its outcome was corrected", %{host: host} do
      execution("finished", [:intent, "ok"])
      last = tip()
      now = System.os_time(:millisecond)
      id = uncertain("open", now)
      drop_contents()
      Process.sleep(5)
      append("policy", %{})
      assert cut_at(host, tip()) == last

      %{journal_sequence: lost, intent_sequence: intent} = Repo.get!(Execution, id)

      append("capability_reconciled", %{
        "execution_id" => id,
        "step_id" => "step",
        "intent_sequence" => intent,
        "outcome_sequence" => lost,
        "native_operation_id" => "operation-1",
        "code" => "ok"
      })

      corrected = tip()
      append("policy", %{})
      {:ok, _} = Replay.rebuild()
      assert cut_at(host, tip()) == tip()
      # The correction is never left alone behind the cut.
      assert cut_at(host, corrected - 1) == last
    end

    test "from the middle of one execution", %{host: host} do
      first = tip()
      execution("whole", [:intent, "ok"])
      last = tip()
      for within <- (first + 1)..(last - 1), do: assert(cut_at(host, within) == first)
      assert cut_at(host, last) == last
    end

    test "of an unresolved local call or a usable approval", %{host: host} do
      first = tip()
      intent = append("capability_intent", %{"operation_id" => "local"})
      assert cut_at(host, tip()) == first
      append("capability_outcome", %{"intent_sequence" => intent.sequence, "code" => "ok"})
      assert cut_at(host, tip()) == tip()
      assert cut_at(host, intent.sequence) == first

      last = tip()
      request = %{"approval_id" => UUIDv7.generate(), "expires_at" => 1}
      requested = append("approval_requested", request)
      assert cut_at(host, tip()) == tip()

      append("approval_expired", Map.put(request, "request_sequence", requested.sequence))
      assert cut_at(host, tip()) == tip()
      assert cut_at(host, requested.sequence) == last

      last = tip()
      usable = System.os_time(:millisecond) + 60_000
      append("approval_requested", %{"approval_id" => UUIDv7.generate(), "expires_at" => usable})
      assert cut_at(host, tip()) == last
    end

    test "of an admission that can still be delivered or executed", %{
      host: host,
      gateway: gateway
    } do
      last = tip()
      request = signed_request(claims(), gateway)
      {:ok, admitted} = Admission.admit(request)
      append("policy", %{})
      assert cut_at(host, tip()) == last

      # Delivery does not end it, because intake still names the admission.
      sequence = admitted.journal_sequence
      assert :ok = Journal.take_delivery(admitted.assertion, sequence)
      assert cut_at(host, tip()) == last

      # The clock may go back by the skew, which would make the claim fresh again.
      Repo.update_all(AssertionUse, set: [expires_at: System.os_time(:millisecond) - 10_000])
      assert cut_at(host, tip()) == last

      expire_claims()
      assert cut_at(host, tip()) == tip()
    end

    test "that still have sealed content, or when nothing is left to remove", %{host: host} do
      last = tip()
      {:ok, content} = Content.seal("output")
      {:ok, _} = Journal.append(%{kind: "request", target: host_id(), content: content})
      assert cut_at(host, tip()) == last
      drop_contents()
      assert cut_at(host, tip()) == tip()
      assert {:error, :no_eligible_cut} = propose(host, 0)
    end

    defp cut_at(host, through) do
      {:ok, manifest} = propose(host, through)
      manifest["sequence"]
    end
  end

  describe "retained evidence" do
    setup %{host: host, gateway: gateway} do
      execution("first", [:expired])
      cut = cut!(host_id(), host, gateway, tip())
      execution("second", [:expired])
      {:ok, cut}
    end

    test "that differs from the acknowledged digest stops a rebuild", %{manifest: manifest} do
      records = Repo.all(Execution)
      marker = Repo.get_by!(Marker, kind: "dispatch")
      Repo.query!("DROP TRIGGER journal_markers_no_update")
      Repo.query!("DROP TRIGGER journal_markers_no_delete")
      Repo.query!("DROP TRIGGER journal_cuts_no_delete")
      Repo.query!("DROP TRIGGER journal_cuts_no_update")

      Repo.query!("UPDATE journal_markers SET key = 'reusable' WHERE kind = 'dispatch'")
      assert Replay.rebuild() == {:error, :snapshot_mismatch}
      assert Replay.verify() == {:error, :snapshot_mismatch}
      Repo.query!("UPDATE journal_markers SET key = ?", [marker.key])
      assert Replay.rebuild() == {:error, :snapshot_mismatch}

      Repo.query!("DELETE FROM journal_markers WHERE kind = 'dispatch'")
      assert Replay.rebuild() == {:error, :snapshot_mismatch}

      # A digest changed to match is not the one the chain recorded.
      digest =
        Repo.all(from m in Marker, order_by: m.sequence)
        |> Enum.reduce(String.duplicate("0", 64), &Marker.digest/2)

      Repo.query!("UPDATE journal_cuts SET snapshot_sha256 = ?", [digest])
      assert Replay.rebuild() == {:error, :snapshot_mismatch}

      Repo.query!("DELETE FROM journal_cuts")
      assert Replay.rebuild() == {:error, {:broken_at, manifest["sequence"] + 1}}
      assert Repo.all(Execution) == records
    end

    test "cannot be changed, forged or reused through the database", %{manifest: manifest} do
      through = manifest["sequence"]

      for sql <- [
            "UPDATE journal_cuts SET entry_hash = 'x'",
            "DELETE FROM journal_cuts",
            "INSERT OR REPLACE INTO journal_cuts SELECT * FROM journal_cuts",
            "UPDATE journal_markers SET key = 'x'",
            "DELETE FROM journal_markers",
            "INSERT OR REPLACE INTO journal_markers SELECT * FROM journal_markers",
            "DELETE FROM journal_entries WHERE sequence = #{through + 1}",
            "INSERT INTO journal_cuts VALUES ('id', #{through + 2}, 'x', 'x', 'x', 'x')",
            "INSERT INTO journal_markers VALUES ('id', 1000, 'dispatch', 'g', 'k', NULL, NULL)"
          ] do
        assert_raise Exqlite.Error, ~r/evidence|append-only/, fn -> Repo.query!(sql) end
      end

      reuse = %{"execution_id" => UUIDv7.generate(), "dispatch_id" => "first"}
      attrs = Map.merge(@actor, %{kind: "execution_recorded", metadata: reuse})
      assert Journal.append(attrs) == {:error, :journal_unavailable}
      assert Repo.aggregate(Approval, :count) == 0
    end
  end
end
