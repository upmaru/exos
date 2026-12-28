defmodule ExOS.Lifecycle.RecordsTest do
  @moduledoc "Executions, approvals and policy installations move with their entry or not at all."
  use ExOS.DataCase

  import ExOS.JournalFixtures, only: [append: 3, execution: 3, execution: 5, tip: 0]

  alias ExOS.Capability.{Approval, Audit}
  alias ExOS.Executions.{Execution, Unsent}
  alias ExOS.{Journal, Lifecycle, UUIDv7}
  alias ExOS.Journal.{Entry, Projection, Replay, Writer}
  alias ExOS.Policy.Installation

  @plan String.duplicate("b", 64)
  @actor %{gateway: "macus", principal: "agent", target: ExOS.GatewayFixtures.host_id()}
  @identity %{"operation_id" => "read", "contract_version" => "1"}

  setup do
    provision_reader()
    :ok
  end

  defp recorded, do: Repo.get!(Execution, execution("dispatch", 100, []))

  defp governed do
    more = %{"governed" => "write"}
    Repo.get!(Execution, execution("d" <> UUIDv7.generate(), 100, [], 9_000_000_000_000, more))
  end

  # A write that waits, with its approval in this state.
  defp waiting(state) do
    %{id: id} = governed()
    _ = approval(state, id, Map.merge(@identity, %{"execution_id" => id, "step_id" => "step"}))
    Repo.get!(Execution, id)
  end

  defp ask(%Execution{id: id} = record, more \\ %{}) do
    ids = %{"approval_id" => id, "execution_id" => id, "step_id" => "step"}
    times = %{"issued_at" => 100, "expires_at" => 9_000_000_000_000, "plan_sha256" => @plan}
    metadata = Enum.reduce([ids, times, more], @identity, &Map.merge(&2, &1))

    with {:ok, moved} <- move(record, "approval_requested", metadata) do
      request = Projection.load(Approval, metadata["approval_id"])
      if request, do: Repo.insert!(request)
      {:ok, moved}
    end
  end

  defp approval(state, id \\ UUIDv7.generate(), more \\ %{}) do
    m = %{"approval_id" => id, "plan_sha256" => @plan}
    request = Map.merge(m, %{"issued_at" => 100, "expires_at" => 9_000_000_000_000})
    request = Map.merge(request, more)
    source = append("approval_requested", request, 100)

    if state == "approved" do
      m = Map.merge(m, %{"decision" => "approve", "request_sequence" => source.sequence})
      actor = %{@actor | principal: "owner"}
      attrs = Map.merge(actor, %{kind: "approval_decided", metadata: m})
      {:ok, _} = Journal.append(attrs, now: 100)
    end

    {:ok, _} = Replay.rebuild()
    record = Repo.get!(Approval, id)
    ^state = record.current_state
    record
  end

  defp installation do
    Repo.insert!(%Installation{
      mode: :standalone,
      issuer: "issuer",
      target: "host",
      generation: 0,
      clock_high_water: 1,
      started_at: 1
    })
  end

  # One transition of each record, as the code that owns it makes it.
  defp cases do
    execution = recorded()
    decided = approval("approved")

    expired = %{
      "approval_id" => decided.id,
      "expires_at" => decided.expires_at,
      "request_sequence" => decided.request_sequence
    }

    [
      {execution, "running", "capability_intent", &intent(&1, %{})},
      {governed(), "awaiting_approval", "approval_requested", &ask/1},
      {governed(), "not_submitted", "execution_not_submitted",
       &Unsent.finish(&1, "plan_refused", 100)},
      {waiting("approved"), "not_submitted", "execution_not_submitted",
       &Unsent.finish(&1, "restarted", 100)},
      {waiting("approved"), "running", "capability_intent", &intent(&1, %{})},
      {decided, "expired", "approval_expired", &move(&1, "approval_expired", expired)},
      {installation(), "ended", "transition",
       &Lifecycle.transition_in_transaction(&1, :system, "end")}
    ]
  end

  defp intent(%Execution{} = record, more) do
    metadata = @identity |> Map.put("execution_id", record.id) |> Map.merge(more)
    move(record, "capability_intent", metadata)
  end

  defp move(record, kind, metadata) do
    attrs = Map.merge(@actor, %{kind: kind, metadata: metadata})
    append = fn -> Journal.append_in_transaction(attrs, 100) end
    Projection.move(record, kind, metadata, append)
  end

  defp state(%schema{id: id}), do: Repo.get!(schema, id)

  test "each record moves once and has one entry for it" do
    for {record, to, kind, move} <- cases() do
      before = tip()
      assert {:ok, _} = Writer.run(fn -> move.(record) end)
      assert %{current_state: ^to} = moved = state(record)
      assert moved.lock_version == record.lock_version + 1
      assert tip() == before + 1
      assert Repo.get!(Entry, tip()).kind == kind
    end

    assert {:ok, _} = Replay.verify()
  end

  test "a record in another state or version than the caller read does not move" do
    for {record, _, _, move} <- cases(),
        change <- [[current_state: "other"], [lock_version: 9]] do
      Repo.update_all(from(r in record.__struct__, where: r.id == ^record.id), set: change)
      now = state(record)
      before = tip()
      assert {:error, _} = Writer.run(fn -> move.(record) end)
      assert state(record) == now
      assert tip() == before

      Repo.update_all(from(r in record.__struct__, where: r.id == ^record.id),
        set: Keyword.take(Map.to_list(record), [:current_state, :lock_version])
      )
    end
  end

  test "without its entry no record moves" do
    records = cases()
    before = tip()

    Repo.query!("""
    CREATE TRIGGER full BEFORE INSERT ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'no space'); END
    """)

    for {record, _, _, move} <- records do
      assert {:error, :journal_unavailable} = Writer.run(fn -> move.(record) end)
      assert state(record) == record
    end

    assert tip() == before
  end

  test "an entry that does not fit the record moves nothing" do
    record = recorded()
    before = tip()

    for wrong <- [%{"operation_id" => "write"}, %{"contract_version" => "2"}, %{"step_id" => "x"}] do
      assert {:error, :journal_unavailable} = Writer.run(fn -> intent(record, wrong) end)
    end

    assert state(record) == record
    assert tip() == before
  end

  test "an outcome ends only the execution whose intent it names" do
    record = recorded()
    other = append("capability_intent", @identity, 100)
    {:ok, {running, entry}} = Writer.run(fn -> intent(record, %{}) end)

    outcome = fn sequence ->
      m = %{"execution_id" => record.id, "code" => "ok", "intent_sequence" => sequence}
      Writer.run(fn -> move(running, "capability_outcome", m) end)
    end

    assert {:error, :journal_unavailable} = outcome.(other.sequence)
    assert state(record) == running
    assert {:ok, {%{current_state: "succeeded", lock_version: 3}, _}} = outcome.(entry.sequence)
  end

  describe "a governed write" do
    test "that ends closes its open request in the same write, or neither ends" do
      write = waiting("pending")
      before = tip()

      Repo.query!("""
      CREATE TRIGGER late BEFORE UPDATE ON executions WHEN NEW.current_state = 'not_submitted'
      BEGIN SELECT RAISE(ABORT, 'no space'); END
      """)

      finish = fn -> Writer.run(fn -> Unsent.finish(write, "restarted", 100) end) end
      assert {:error, _} = finish.()
      assert state(write) == write
      assert Repo.get!(Approval, write.id).current_state == "pending"
      assert tip() == before

      Repo.query!("DROP TRIGGER late")
      assert {:ok, %{current_state: "not_submitted", reason: "restarted"}} = finish.()
      assert Repo.get!(Approval, write.id).current_state == "expired"
      assert tip() == before + 2
      assert {:ok, _} = Replay.verify()
    end

    test "that started or ended is not ended again" do
      write = waiting("approved")
      {:ok, {running, _}} = Writer.run(fn -> intent(write, %{}) end)
      before = tip()

      for reason <- ["restarted", "expired"],
          do: Writer.run(fn -> Unsent.finish(running, reason, 100) end)

      assert state(write) == running
      assert tip() == before
    end

    test "runs only after it waited, and never ends as denied" do
      write = governed()
      denied = %{"execution_id" => write.id, "code" => "unavailable"}
      assert {:error, :journal_unavailable} = Writer.run(fn -> intent(write, %{}) end)
      move = fn -> move(write, "capability_denied", denied) end
      assert {:error, :journal_unavailable} = Writer.run(move)
      assert state(write) == write
    end

    test "waits only for its own request, and nothing else can wait" do
      write = governed()

      for wrong <- [
            %{"approval_id" => UUIDv7.generate()},
            %{"operation_id" => "other"},
            %{"contract_version" => "2"},
            %{"step_id" => "other"}
          ] do
        assert {:error, :journal_unavailable} = Writer.run(fn -> ask(write, wrong) end)
      end

      assert state(write) == write
      core = recorded()
      assert {:error, :journal_unavailable} = Writer.run(fn -> ask(core) end)
      assert state(core) == core
    end
  end

  # Such an entry could only come from a defect. It must not become a state.
  test "a journal with a transition that the graph does not allow is not rebuilt" do
    execution = recorded()
    m = %{"execution_id" => execution.id, "step_id" => "step"}
    append("execution_not_submitted", Map.put(m, "deadline", execution.deadline), 100)
    {:ok, _} = Replay.rebuild()
    closed = state(execution)

    append("capability_denied", Map.put(m, "code", "unavailable"), 100)
    assert {:error, :journal_unavailable} = Replay.verify()
    assert {:error, :journal_unavailable} = Replay.rebuild()
    assert state(execution) == closed
  end

  describe "an intent that consumes an approval and starts an execution" do
    setup do
      %{execution: recorded(), approval: approval("approved")}
    end

    defp consume(approval, execution) do
      metadata =
        Map.merge(@identity, %{
          "execution_id" => execution.id,
          "approval_id" => approval.id,
          "plan_sha256" => approval.plan_sha256,
          "decision_sequence" => approval.decision_sequence
        })

      attrs = Map.merge(@actor, %{kind: "capability_intent", metadata: metadata})
      append = fn -> Audit.append_and_project(attrs, 100) end

      Writer.run(fn -> Projection.move(approval, "capability_intent", metadata, append) end)
    end

    test "is one entry for both", ctx do
      before = tip()
      assert {:ok, {_, entry}} = consume(ctx.approval, ctx.execution)
      assert tip() == before + 1
      assert entry.sequence == tip()

      assert %{current_state: "consumed", lock_version: 3, intent_sequence: sequence} =
               state(ctx.approval)

      assert %{current_state: "running", lock_version: 2, journal_sequence: ^sequence} =
               state(ctx.execution)

      assert sequence == entry.sequence
      assert {:ok, _} = Replay.verify()
    end

    test "moves neither if the execution cannot start", ctx do
      append("execution_not_submitted", expiry(ctx.execution), 100)
      {:ok, _} = Replay.rebuild()
      before = tip()
      assert {:error, :journal_unavailable} = consume(ctx.approval, ctx.execution)
      assert state(ctx.approval) == ctx.approval
      assert state(ctx.execution).current_state == "not_submitted"
      assert tip() == before
    end

    test "moves neither if the second record cannot be stored", ctx do
      before = tip()

      for table <- ["executions", "capability_approvals"] do
        Repo.query!("""
        CREATE TRIGGER late BEFORE UPDATE ON #{table} WHEN NEW.lock_version = OLD.lock_version
        BEGIN SELECT RAISE(ABORT, 'no space'); END
        """)

        assert {:error, :journal_unavailable} = consume(ctx.approval, ctx.execution)
        assert state(ctx.approval) == ctx.approval
        assert state(ctx.execution) == ctx.execution
        assert tip() == before
        Repo.query!("DROP TRIGGER late")
      end
    end

    test "cannot use an approval twice", ctx do
      assert {:ok, _} = consume(ctx.approval, ctx.execution)
      before = tip()
      assert {:error, :journal_unavailable} = consume(state(ctx.approval), ctx.execution)
      assert tip() == before
    end

    defp expiry(execution),
      do: %{"execution_id" => execution.id, "step_id" => "step", "deadline" => execution.deadline}
  end
end
