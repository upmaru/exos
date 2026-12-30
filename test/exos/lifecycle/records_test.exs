defmodule ExOS.Lifecycle.RecordsTest do
  @moduledoc "Executions, approvals and policy installations move with their entry or not at all."
  use ExOS.DataCase

  import ExOS.JournalFixtures,
    only: [append: 3, execution: 3, execution: 5, namespace: 1, tip: 0, uncertain: 3]

  alias ExOS.Capability.{Approval, Audit}
  alias ExOS.{Executions, Journal, Lifecycle, UUIDv7}
  alias ExOS.Executions.{Events, Execution, Unsent}
  alias ExOS.Journal.{Entry, Projection, Replay, Visibility, Writer}
  alias ExOS.Policy.Installation

  @plan String.duplicate("b", 64)
  @actor %{gateway: "macus", principal: "agent", target: ExOS.GatewayFixtures.host_id()}
  @identity %{"operation_id" => "read", "contract_version" => "1"}
  @void %{"code" => "revoked", "submitted" => false, "reason" => "provider_refused"}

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
      attrs = %{kind: "approval_decided", metadata: m, namespace: namespace(m)}
      attrs = Map.merge(actor, attrs)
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
      {running(), "running", "capability_accepted", &accept(&1, "operation")},
      {unknown(), "succeeded", "capability_reconciled", &correct(&1, %{"code" => "ok"})},
      {unknown(), "failed", "capability_reconciled", &correct(&1, %{"code" => "failed"})},
      {unknown(), "not_submitted", "capability_reconciled", &correct(&1, @void)},
      {decided, "expired", "approval_expired", &move(&1, "approval_expired", expired)},
      {installation(), "ended", "transition",
       &Lifecycle.transition_in_transaction(&1, :system, "end")}
    ]
  end

  defp intent(%Execution{} = record, more) do
    metadata = @identity |> Map.put("execution_id", record.id) |> Map.merge(more)
    move(record, "capability_intent", metadata)
  end

  # A write that a provider may have got.
  defp running do
    write = waiting("approved")
    {:ok, {running, _}} = Writer.run(fn -> intent(write, %{}) end)
    running
  end

  # One whose provider could not say how it ended.
  defp unknown do
    record = running()
    m = %{"execution_id" => record.id, "intent_sequence" => record.intent_sequence}
    m = Map.merge(@identity, Map.put(m, "code", "indeterminate"))
    {:ok, {unknown, _}} = Writer.run(fn -> move(record, "capability_outcome", m) end)
    unknown
  end

  defp correct(%Execution{} = record, fields) do
    metadata =
      Map.merge(@identity, %{
        "execution_id" => record.id,
        "intent_sequence" => record.intent_sequence,
        "outcome_sequence" => record.journal_sequence
      })

    move(record, "capability_reconciled", Map.merge(metadata, fields))
  end

  defp accept(%Execution{} = record, native) do
    ids = %{"execution_id" => record.id, "intent_sequence" => record.intent_sequence}
    metadata = @identity |> Map.merge(ids) |> Map.put("native_operation_id", native)
    move(record, "capability_accepted", metadata)
  end

  defp move(record, kind, metadata) do
    attrs = %{kind: kind, metadata: metadata, namespace: namespace(metadata)}
    attrs = Map.merge(@actor, attrs)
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

    test "is accepted once, by whoever is first, and under one ID" do
      record = running()
      before = tip()
      accept = fn n -> Task.async(fn -> Writer.run(fn -> accept(record, "op-#{n}") end) end) end
      results = 1..8 |> Enum.map(accept) |> Task.await_many()
      assert [{:ok, {accepted, _}}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert state(record) == accepted
      assert accepted.current_state == "running"
      assert tip() == before + 1

      ids = %{"execution_id" => record.id, "intent_sequence" => record.intent_sequence}

      finish = fn native ->
        m = Map.merge(ids, %{"code" => "ok", "native_operation_id" => native})
        Writer.run(fn -> move(accepted, "capability_outcome", Map.merge(@identity, m)) end)
      end

      assert {:error, :journal_unavailable} = finish.("another")
      assert {:ok, {%{current_state: "succeeded"}, _}} = finish.(accepted.native_operation_id)
      assert {:ok, _} = Replay.verify()
    end

    test "is corrected once, by whoever is first" do
      record = unknown()
      before = tip()

      results =
        for(n <- 1..8, do: %{"code" => Enum.at(["ok", "failed"], rem(n, 2))})
        |> Enum.map(&Task.async(fn -> Writer.run(fn -> correct(record, &1) end) end))
        |> Task.await_many()

      assert [{:ok, {corrected, _}}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert corrected.current_state in ["succeeded", "failed"]
      assert corrected.lock_version == record.lock_version + 1
      assert state(record) == corrected
      assert tip() == before + 1
      assert {:ok, _} = Replay.verify()
      assert {:ok, _} = Replay.rebuild()
      assert state(record) == corrected
    end

    test "is corrected only by an entry that names its intent and its outcome" do
      record = unknown()

      for wrong <- [
            %{"intent_sequence" => record.journal_sequence},
            %{"outcome_sequence" => record.intent_sequence},
            %{"outcome_sequence" => nil},
            %{"operation_id" => "other", "step_id" => "other"},
            %{"native_operation_id" => "a b"}
          ] do
        fields = Map.put(wrong, "code", "ok")
        assert {:error, :journal_unavailable} = Writer.run(fn -> correct(record, fields) end)
      end

      # A write that runs has no outcome to correct, and a second outcome is no correction.
      open = running()
      fields = %{"code" => "ok", "outcome_sequence" => open.journal_sequence}
      assert {:error, :journal_unavailable} = Writer.run(fn -> correct(open, fields) end)

      again = %{
        "execution_id" => record.id,
        "intent_sequence" => record.intent_sequence,
        "code" => "ok"
      }

      outcome = fn -> move(record, "capability_outcome", Map.merge(@identity, again)) end
      assert {:error, :journal_unavailable} = Writer.run(outcome)
      assert state(record) == record
      assert state(open) == open
      assert {:ok, _} = Replay.verify()
    end

    # Each record with an entry that says that nothing was submitted, and a native ID.
    defp contradictions do
      native = %{"native_operation_id" => "operation"}
      started = running()
      {:ok, {accepted, _}} = Writer.run(fn -> accept(started, "operation") end)
      ids = &%{"execution_id" => &1.id, "intent_sequence" => &1.intent_sequence}
      lost = accepted |> ids.() |> Map.merge(native) |> Map.put("code", "indeterminate")
      lost = Map.merge(@identity, lost)
      {:ok, {lost, _}} = Writer.run(fn -> move(accepted, "capability_outcome", lost) end)
      open = running()
      unknown = unknown()
      void = &Enum.reduce([ids.(&1), @void, &2], @identity, fn m, acc -> Map.merge(acc, m) end)
      named = &%{"outcome_sequence" => &1.journal_sequence}

      [
        {lost, "capability_reconciled", void.(lost, Map.merge(native, named.(lost)))},
        {lost, "capability_reconciled", void.(lost, named.(lost))},
        {unknown, "capability_reconciled", void.(unknown, Map.merge(native, named.(unknown)))},
        {open, "capability_outcome", void.(open, native)}
      ]
    end

    test "that the backend took is never called not submitted" do
      for {record, kind, metadata} <- contradictions() do
        before = tip()

        assert {:error, :journal_unavailable} =
                 Writer.run(fn -> move(record, kind, metadata) end)

        assert state(record) == record
        assert tip() == before
      end

      assert {:ok, _} = Replay.verify()
    end

    for n <- 0..3 do
      test "is not rebuilt from a journal that calls it not submitted all the same (#{n})" do
        {record, kind, metadata} = Enum.at(contradictions(), unquote(n))
        assert {:ok, _} = Replay.verify()
        append(kind, Map.put(metadata, "step_id", record.step_id), 100)
        assert {:error, :journal_unavailable} = Replay.verify()
        assert {:error, :journal_unavailable} = Replay.rebuild()
        assert state(record) == record
      end
    end

    test "is not corrected to an end that nobody knows, and the writer goes on" do
      record = unknown()
      before = tip()
      writer = Process.whereis(Writer)

      for fields <- [
            %{"code" => "indeterminate"},
            %{"code" => "revoked"},
            %{"code" => "surprise"},
            %{"code" => 7},
            %{"code" => nil},
            %{},
            %{"submitted" => false},
            %{@void | "reason" => "surprise"},
            %{@void | "submitted" => nil}
          ] do
        assert {:error, :journal_unavailable} = Writer.run(fn -> correct(record, fields) end)
        assert state(record) == record
        assert tip() == before
      end

      assert Process.whereis(Writer) == writer

      assert {:ok, {%{current_state: "not_submitted"} = ended, _}} =
               Writer.run(fn -> correct(record, @void) end)

      assert Execution.stage(ended.current_state, ended.reason, ended.native_operation_id) ==
               %{stage: "not_submitted", reason: "provider_refused"}

      assert {:ok, _} = Replay.verify()
    end

    for code <- ["indeterminate", "surprise"] do
      test "is not rebuilt from a correction that says #{code}" do
        record = unknown()

        correction = %{
          "execution_id" => record.id,
          "step_id" => record.step_id,
          "intent_sequence" => record.intent_sequence,
          "outcome_sequence" => record.journal_sequence,
          "code" => unquote(code)
        }

        append("capability_reconciled", correction, 100)
        assert {:error, :journal_unavailable} = Replay.verify()
        assert state(record) == record
      end
    end

    test "that was corrected shows each stage, and its result to its submitter" do
      previous = for key <- [Audit, Executions], do: {key, Application.fetch_env(:exos, key)}
      target = @actor.target
      Application.put_env(:exos, Audit, %{{"macus", "owner", target} => ["journal.read"]})
      Application.put_env(:exos, Executions, %{{"macus", "agent", target} => %{read_own: true}})

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, prior} -> Application.put_env(:exos, key, prior)
            :error -> Application.delete_env(:exos, key)
          end
        end
      end)

      now = System.os_time(:millisecond)
      id = uncertain("late", now, now)
      agent = %{gateway: "macus", principal: "agent", target: target, scopes: ["executions.read"]}
      agent = Map.merge(agent, %{api_version: "1", generation: nil})
      {:ok, %{events: events}} = Events.page(agent, "executions:" <> id, 0)
      stages = for {"execution", e} <- events, do: {e.stage, e[:native_operation_id]}

      assert stages == [
               {"recorded", nil},
               {"awaiting_approval", nil},
               {"running", nil},
               {"running", "operation-1"},
               {"indeterminate", "operation-1"},
               {"succeeded", "operation-1"}
             ]

      correction = Repo.get_by!(Entry, kind: "capability_reconciled")
      {:ok, access} = Visibility.new(agent)
      assert Visibility.content(access, correction) == :ok
      {:ok, access} = Visibility.new(%{agent | principal: "owner", scopes: ["journal.read"]})
      assert Visibility.content(access, correction) == {:error, :content_forbidden}

      owner = %{agent | principal: "owner", scopes: ["journal.read"]}
      assert {:ok, history} = Audit.lookup(owner, id)
      assert [_, _, accepted, lost, last] = history
      assert accepted.metadata["native_operation_id"] == "operation-1"
      assert last.metadata["outcome_sequence"] == lost.sequence
    end

    test "keeps the native ID that was recorded first, in a known form" do
      record = running()

      for id <- ["", "a b", String.duplicate("a", 129), "a\n", nil],
          do: assert({:error, _} = Writer.run(fn -> accept(record, id) end))

      assert state(record) == record
      longest = String.duplicate("a", 128)
      assert {:ok, {accepted, _}} = Writer.run(fn -> accept(record, longest) end)
      assert accepted.native_operation_id == longest
      # Neither the row nor the version says that anything else changed.
      assert {accepted.current_state, accepted.lock_version} == {"running", 4}
      assert {:ok, _} = Replay.rebuild()
      assert state(record) == accepted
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

  for kind <- ~w(capability_accepted capability_reconciled) do
    test "a #{kind} of an execution that never existed is not skipped" do
      append(unquote(kind), %{"execution_id" => UUIDv7.generate(), "code" => "ok"}, 100)
      assert {:error, :journal_unavailable} = Replay.verify()
    end
  end

  # The database refuses a second outcome as well. Replay does not rely on that.
  test "a second outcome is no correction of the first one" do
    record = unknown()
    Repo.query!("DROP TRIGGER journal_entries_no_replace")
    Repo.query!("DROP INDEX journal_capability_outcomes")
    ids = %{"execution_id" => record.id, "intent_sequence" => record.intent_sequence}
    append("capability_outcome", Map.put(ids, "code", "ok"), 100)
    assert {:error, :journal_unavailable} = Replay.verify()
    assert {:error, :journal_unavailable} = Replay.rebuild()
    assert state(record) == record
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
