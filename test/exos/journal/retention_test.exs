defmodule ExOS.Journal.RetentionTest do
  @moduledoc "What retention removes, in which order, what it keeps, and what it writes down."
  use ExOS.DataCase

  import ExOS.JournalFixtures
  import ExUnit.CaptureLog

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.{Journal, UUIDv7}
  alias ExOS.Journal.{Checkpoint, Content, Entry, Projection, Replay, Retention, Signer, Storage}
  alias Teals.MLDSA65

  @digest String.duplicate("a", 64)
  @day 86_400_000

  setup do
    {gateway_public, gateway_key} = keypair()
    :ok = Keys.put(seed(gateway_public))
    previous = Application.fetch_env!(:exos, Retention)

    on_exit(fn ->
      Keys.put({:error, :no_seed})
      Application.put_env(:exos, Retention, previous)
      Application.delete_env(:exos, Storage)
      # The next test starts with storage reported as available.
      :sys.replace_state(Retention, &%{&1 | low: false})
    end)

    {:ok, gateway: gateway_key}
  end

  defp limits(overrides),
    do: Application.put_env(:exos, Retention, Keyword.merge([free_bytes: 0], overrides))

  defp free(bytes), do: Application.put_env(:exos, Storage, fn -> {:ok, bytes} end)
  defp ago(days), do: System.os_time(:millisecond) - days * @day

  defp stored, do: Repo.all(from c in Content, order_by: c.journal_sequence)
  defp sequences, do: Enum.map(stored(), & &1.journal_sequence)

  defp events(name) do
    for %{"kind" => "journal", "metadata" => %{"event" => ^name} = m} <- documents(), do: m
  end

  describe "content" do
    test "past its age goes first, and its entries stay verifiable" do
      old = execution("old", ago(31), [:intent, "ok"])
      execution("new", ago(29), [:intent, "ok"])
      before = documents()
      [first, second | kept] = stored()

      :ok = Retention.sweep()

      assert stored() == kept
      assert [pruned] = events("content_pruned")

      assert pruned == %{
               "event" => "content_pruned",
               "reason" => "age",
               "from" => first.journal_sequence,
               "through" => second.journal_sequence,
               "count" => 2,
               "bytes" => byte_size(first.sealed) + byte_size(second.sealed)
             }

      # No entry changed or left, whatever its age, and each keeps its digest.
      assert Enum.drop(documents(), -1) == before
      assert Repo.get!(Entry, first.journal_sequence).content_sha256 == Content.digest(first)
      assert Repo.get!(Execution, old).current_state == "succeeded"
      assert Replay.verify() == {:ok, tip()}

      # Nothing is due any more, so nothing more is written.
      last = tip()
      :ok = Retention.sweep()
      assert tip() == last
    end

    test "over the budget goes oldest first until the budget holds" do
      for n <- 1..4, do: execution("e#{n}", ago(1), [:intent, "ok"])
      sizes = Enum.map(stored(), &byte_size(&1.sealed))
      all = sequences()
      limits(content_bytes: Enum.sum(Enum.drop(sizes, 3)))

      :ok = Retention.sweep()
      assert sequences() == Enum.drop(all, 3)
      assert [%{"reason" => "budget", "count" => 3}] = events("content_pruned")

      limits(content_bytes: Enum.sum(Enum.drop(sizes, 3)) - 1)
      :ok = Retention.sweep()
      assert sequences() == Enum.drop(all, 4)
      assert [_, %{"count" => 1}] = events("content_pruned")
    end

    test "is journaled in batches that name one reason each" do
      for n <- 1..501, do: append("request", %{}, ago(40), "c#{n}")
      for n <- 1..3, do: append("request", %{}, ago(1), "d#{n}")
      limits(content_bytes: 1)
      :ok = Retention.sweep()
      assert stored() == []

      assert [{"age", 500}, {"age", 1}, {"budget", 3}] ==
               Enum.map(events("content_pruned"), &{&1["reason"], &1["count"]})
    end

    for open <- [
          "a recorded receipt",
          "a waiting write",
          "a running execution",
          "a local call",
          "an approval"
        ] do
      test "of #{open} that is still open stays, with everything after it" do
        finished = append("request", %{}, ago(40), "done")
        open(unquote(open))
        append("request", %{}, ago(40), "after")
        [first | rest] = sequences()
        assert first == finished.sequence
        assert length(rest) == 2
        :ok = Retention.sweep()
        assert sequences() == rest
      end
    end

    defp open("a recorded receipt"), do: execution("recorded", ago(40), [], ago(-1))

    defp open("a waiting write") do
      id = execution("waits", ago(40), [], ago(-1), %{"governed" => "write"})
      ids = %{"approval_id" => id, "execution_id" => id, "step_id" => "step"}
      operation = %{"operation_id" => "read", "contract_version" => "1"}
      times = %{"issued_at" => ago(40), "expires_at" => ago(-1), "plan_sha256" => @digest}
      metadata = ids |> Map.merge(operation) |> Map.merge(times)
      append("approval_requested", metadata, ago(40))
      {:ok, _} = Replay.rebuild()
      %{current_state: "awaiting_approval"} = Repo.get!(Execution, id)
    end

    defp open("a running execution"), do: execution("running", ago(40), [:intent])
    defp open("a local call"), do: append("capability_intent", %{}, ago(40), "input")
    defp open("an approval"), do: approval(ago(-1))

    test "is not kept by a receipt that expired unseen or an indeterminate execution" do
      expired = execution("expired", ago(40), [], ago(39))
      unknown = execution("unknown", ago(40), [:intent, "indeterminate"])
      :ok = Retention.sweep()
      assert stored() == []
      assert Repo.get!(Execution, expired).current_state == "not_submitted"
      assert Repo.get!(Execution, unknown).current_state == "indeterminate"
      assert Replay.verify() == {:ok, tip()}
    end

    test "never leaves without its record" do
      append("request", %{}, ago(40), "one")
      append("request", %{}, ago(40), "two")
      before = stored()
      refused = "journal contents are append-only"

      # Neither directly, nor under an entry that is no longer the latest, nor beyond
      # the range that the latest one names.
      delete = fn -> Repo.delete_all(Content) end
      assert_raise Exqlite.Error, ~r/#{refused}/, delete
      range = %{"event" => "content_pruned", "from" => 1, "through" => tip()}
      append("journal", range, ago(0))
      append("policy", %{}, ago(0))
      assert_raise Exqlite.Error, ~r/#{refused}/, delete
      append("journal", %{range | "through" => hd(sequences())}, ago(0))
      assert_raise Exqlite.Error, ~r/#{refused}/, delete

      # If the record cannot be written, the content stays.
      Repo.query!("""
      CREATE TRIGGER full BEFORE INSERT ON journal_entries WHEN NEW.kind = 'journal'
      BEGIN SELECT RAISE(ABORT, 'full'); END
      """)

      capture_log(fn -> :ok = Retention.sweep() end)
      assert stored() == before
      Repo.query!("DROP TRIGGER full")
      :ok = Retention.sweep()
      assert stored() == []
    end
  end

  describe "entries" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      {:ok, handle, der} = MLDSA65.generate_key()
      {:ok, public} = MLDSA65.public_key(handle)
      file = Path.join(dir, "host.der")
      File.write!(file, der)
      start_supervised!({Signer, file: file})
      {:ok, public: public}
    end

    # The gateway's part: verify what it can see, then sign.
    defp agree(public, manifest, gateway) do
      {:ok, saved} = Signer.issue(host_id())
      entries = Enum.take_while(documents(), &(&1["sequence"] <= saved["sequence"]))
      :ok = Checkpoint.verify_cut(host_id(), public, saved, nil, manifest, entries)
      acknowledge(manifest, gateway)
    end

    test "leave only past the metadata age, after their content and with an acknowledgement", %{
      gateway: gateway,
      public: public
    } do
      execution("older", ago(450), [:intent, "ok"])
      old = execution("old", ago(400), [:intent, "ok"])
      last = tip()
      execution("newer", ago(300), [:intent, "ok"])

      # The content is still there, so its entries cannot go.
      assert Retention.propose_cut(host_id()) == {:error, :no_eligible_cut}
      :ok = Retention.sweep()
      assert stored() == []

      {:ok, manifest} = Retention.propose_cut(host_id())
      assert manifest["sequence"] == last
      acknowledgement = agree(public, manifest, gateway)

      # The sweep never removes entries on its own.
      :ok = Retention.sweep()
      assert Repo.aggregate(Entry, :min, :sequence) == 1

      # The age counts when they are removed, not when the manifest was signed.
      # With 425 days a part of the manifest has reached it, and with 500 days nothing.
      for days <- [425, 500] do
        limits(metadata_age_ms: days * @day)
        refused = Retention.prune_entries(host_id(), manifest, acknowledgement)
        assert refused == {:error, :no_eligible_cut}
      end

      assert Retention.propose_cut(host_id()) == {:error, :no_eligible_cut}
      limits([])

      assert {:error, :invalid_acknowledgement} =
               Retention.prune_entries(host_id(), manifest, manifest)

      assert {:ok, entry} = Retention.prune_entries(host_id(), manifest, acknowledgement)
      assert Journal.metadata(entry)["event"] == "entries_pruned"
      assert Repo.aggregate(Entry, :min, :sequence) == last + 1
      assert is_nil(Repo.get(Execution, old))
      assert Projection.dispatch("macus", "old") == :expired
      assert Replay.verify() == {:ok, tip()}
      assert Retention.propose_cut(host_id()) == {:error, :no_eligible_cut}
    end

    for {name, stages} <- [running: [:intent], indeterminate: [:intent, "indeterminate"]] do
      test "of an execution that is #{name} stay at any age" do
        execution("finished", ago(4000), [:intent, "ok"])
        finished = tip()
        id = execution("open", ago(4000), unquote(stages))
        append("policy", %{}, ago(4000))
        drop_contents()
        :ok = Retention.sweep()
        assert {:ok, %{"sequence" => ^finished}} = Retention.propose_cut(host_id())
        assert Repo.get!(Execution, id).current_state == unquote(to_string(name))
      end
    end

    test "of an indeterminate write stay for the whole window after its correction" do
      execution("finished", ago(4000), [:intent, "ok"])
      finished = tip()
      open = uncertain("open", ago(4000))
      drop_contents()
      :ok = Retention.sweep()
      assert {:ok, %{"sequence" => ^finished}} = Retention.propose_cut(host_id())
      assert Repo.get!(Execution, open).current_state == "indeterminate"
    end

    test "of a corrected write count from the correction" do
      id = uncertain("late", ago(40), ago(20))
      assert Repo.get!(Execution, id).current_state == "succeeded"
      drop_contents()
      limits(metadata_age_ms: @day, reconciliation_ms: 30 * @day)
      assert Retention.propose_cut(host_id()) == {:error, :no_eligible_cut}
      limits(metadata_age_ms: @day, reconciliation_ms: 10 * @day)
      last = tip()
      assert {:ok, %{"sequence" => ^last}} = Retention.propose_cut(host_id())
    end

    test "stay for the reconciliation window after their execution ended" do
      execution("ended", ago(20), [:intent, "ok"])
      drop_contents()
      limits(metadata_age_ms: @day)
      assert Retention.propose_cut(host_id()) == {:error, :no_eligible_cut}
      limits(metadata_age_ms: @day, reconciliation_ms: 10 * @day)
      assert {:ok, _} = Retention.propose_cut(host_id())
    end
  end

  describe "a disk below its floor" do
    test "loses eligible content first, and new work only if that is not enough" do
      append("request", %{}, ago(1), String.duplicate("x", 200_000))
      append("request", %{}, ago(1), "newer")
      [_, newer] = sequences()
      floor = 100_000_000
      limits(free_bytes: floor)

      free(floor)
      assert Retention.ready() == :ok
      assert length(sequences()) == 2

      # The pages that the first one leaves behind are room for the journal.
      free(floor - 100_000)
      assert Retention.ready() == :ok
      assert sequences() == [newer]
      assert [%{"reason" => "space", "count" => 1}] = events("content_pruned")
      assert events("storage_low") == []

      free(floor - 10_000_000)
      log = capture_log(fn -> assert Retention.ready() == {:error, :storage_low} end)
      assert log =~ "New work is refused"
      assert sequences() == []
      assert [%{"reason" => "below_floor"}] = events("storage_low")

      # The condition is written down once, and so is its end.
      assert Retention.ready() == {:error, :storage_low}
      assert [_] = events("storage_low")
      free(floor)
      assert Retention.ready() == :ok
      assert [_] = events("storage_recovered")
    end

    test "keeps content of open work and never counts on pages for the WAL" do
      append("capability_intent", %{}, ago(1), "input")
      limits(free_bytes: 100_000_000)
      free(60_000_000)
      capture_log(fn -> assert Retention.ready() == {:error, :storage_low} end)
      assert [_] = sequences()

      append("request", %{}, ago(1), "more")
      free(1_000_000)
      assert Retention.ready() == {:error, :storage_low}
      assert length(sequences()) == 2
    end

    test "counts as low when it cannot be measured or the check is down" do
      limits(free_bytes: 1)
      Application.put_env(:exos, Storage, fn -> {:error, :unmeasurable} end)
      capture_log(fn -> assert Retention.ready() == {:error, :storage_low} end)
      :ok = Supervisor.terminate_child(ExOS.Supervisor, Retention)
      assert Retention.ready() == {:error, :storage_low}
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Retention)
    end

    test "is measured on the filesystem of the database" do
      assert {:ok, bytes} = Storage.free(System.tmp_dir!())
      assert bytes > 0
      assert Storage.free("/nonexistent/exos") == {:error, :unmeasurable}
    end
  end

  test "invalid limits are refused, and content never outlives its entry" do
    for invalid <- [[content_bytes: 0], [content_age_ms: "1"], [free_bytes: -1], [other: 1]] do
      limits(invalid)
      assert_raise ArgumentError, &Retention.limits/0
    end

    limits(metadata_age_ms: 5, reconciliation_ms: 7, content_age_ms: 9)
    assert %{metadata_age_ms: 7, content_age_ms: 7} = Retention.limits()
  end

  defp approval(expires_at) do
    id = UUIDv7.generate()
    metadata = %{"approval_id" => id, "issued_at" => ago(40), "expires_at" => expires_at}
    metadata = Map.merge(metadata, %{"plan_sha256" => @digest, "correlation_id" => id})
    append("approval_requested", metadata, ago(40), "preview")
    Repo.insert!(Projection.load(Approval, id))
  end
end
