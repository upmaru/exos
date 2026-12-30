defmodule ExOS.ApprovalsTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Approval, Approvals, Audit, Registry, Runtime}
  alias ExOS.{Dispatcher, Journal}
  alias ExOS.Journal.{Entry, Replay}

  defmodule Delete do
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      text = %{"type" => "string", "maxLength" => 32}

      %{
        operation_id: "fixture.delete",
        contract_version: "1",
        description: "Remove a document from the selected profile.",
        permissions: ["document.delete"],
        resource_fields: ["profile"],
        namespace_field: nil,
        input_schema: object(%{"profile" => text, "document" => text}),
        result_schema: object(%{"removed" => %{"type" => "boolean"}}),
        effects: :destructive,
        idempotent: false,
        failure_codes: [:not_found],
        approval: :required,
        rollback: :unsupported
      }
    end

    defp object(properties) do
      %{
        "type" => "object",
        "properties" => properties,
        "required" => Map.keys(properties),
        "additionalProperties" => false
      }
    end

    @impl true
    def execute(context, input) do
      send(ExOS.ApprovalsTest, {:called, context, input})
      document = input["document"]

      removed =
        Agent.get_and_update(__MODULE__, fn docs ->
          {document in docs, List.delete(docs, document)}
        end)

      case document do
        "exception" ->
          raise "sensitive detail"

        "malformed" ->
          {:ok, %{"removed" => "unknown"}}

        "timeout" ->
          send(ExOS.ApprovalsTest, :effect_done)
          Process.sleep(:infinity)

        _ ->
          {:ok, %{"removed" => removed}}
      end
    end
  end

  defmodule Replacement do
    defdelegate descriptor(), to: Delete
    defdelegate execute(context, input), to: Delete
  end

  @operation "fixture.delete"
  @input %{"profile" => "alpha", "document" => "private-name"}
  @caller %{gateway: "local", principal: "alice", target: "pi", scopes: ["document.delete"]}
  @owner %{gateway: "local", principal: "owner", target: "pi", scopes: ["approvals.decide"]}

  setup do
    provision_reader()
    Process.register(self(), __MODULE__)

    start_supervised!(%{
      id: Delete,
      start: {Agent, :start_link, [fn -> ["private-name"] end, [name: Delete]]}
    })

    :ok = Registry.register(Delete)

    previous =
      for key <- [Dispatcher, Approvals, Audit, :approval_ttl_ms],
          do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      Registry.withdraw(@operation)

      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end
    end)

    Application.put_env(:exos, Dispatcher, %{
      key(@caller) => grants(@caller.scopes),
      key(%{@caller | principal: "bob"}) => grants(@caller.scopes),
      key(%{@caller | target: "vm"}) => grants(@caller.scopes),
      key(%{@caller | gateway: "other"}) => grants(@caller.scopes)
    })

    Application.put_env(:exos, Approvals, %{
      key(@owner) => grants(@owner.scopes),
      key(@caller) => grants(@owner.scopes)
    })

    Application.put_env(:exos, Audit, %{{"local", "owner", "pi"} => ["journal.read"]})
  end

  test "destructive contracts require approval and an explicit resource" do
    descriptor = Delete.descriptor()
    refute ExOS.Capability.valid?(%{descriptor | approval: :none})
    refute ExOS.Capability.valid?(%{descriptor | resource_fields: []})

    refute ExOS.Capability.valid?(
             put_in(descriptor, [:input_schema, "properties", "approved"], %{"type" => "boolean"})
           )
  end

  test "dry run previews the exact effect and records only metadata until explicit approval" do
    plan = preview()
    id = plan.approval_id

    assert %{
             effects: "destructive",
             input: @input,
             principal: "alice",
             target: "pi",
             operation_id: @operation,
             contract_version: "1"
           } = plan

    assert plan.expires_at > System.os_time(:millisecond)
    assert {:error, %{code: :approval_required}} = execute(id)
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    assert Approvals.decide(@owner, plan, :approve) == {:error, :approval_required}
    untouched()

    assert {:ok, %{correlation_id: correlation, result: %{"removed" => true}}} = execute(id)
    assert_received {:called, %{correlation_id: ^correlation}, @input}
    assert Agent.get(Delete, & &1) == []
    assert {:error, %{code: :approval_required}} = execute(id)
    refute_received {:called, _, _}

    operator = %{@owner | scopes: ["journal.read"]}
    assert {:ok, [request, decision]} = Audit.lookup(operator, id)
    assert {:ok, [intent, outcome]} = Audit.lookup(operator, correlation)
    assert request.kind == "approval_requested"
    assert decision.principal == "owner"
    assert decision.metadata["request_sequence"] == request.sequence
    assert intent.metadata["decision_sequence"] == decision.sequence
    assert intent.metadata["approval_id"] == id
    assert outcome.metadata["approval_id"] == id
    assert Repo.get!(Approval, id).intent_sequence == intent.sequence
    assert request.metadata["plan_sha256"] == intent.metadata["plan_sha256"]
    for event <- Repo.all(Entry), do: refute(event.metadata =~ "private-name")
    assert {:ok, 7} = Journal.verify_chain()
  end

  test "rebuilding an approval preserves its original time, actor and single use" do
    id = approved()
    assert {:ok, _} = execute(id)
    assert_received {:called, _, _}
    record = Repo.get!(Approval, id)

    assert Journal.metadata(Repo.get!(Entry, record.request_sequence))["issued_at"] ==
             record.issued_at

    Repo.update_all(Approval, set: [intent_sequence: nil])
    assert {:error, %{code: :journal_unavailable}} = execute(id)
    Repo.delete_all(Approval)
    assert {:ok, _} = Replay.rebuild()
    assert Repo.get!(Approval, id) == record
    assert {:error, %{code: :approval_required}} = execute(id)
    refute_received {:called, _, _}
  end

  test "missing approval, asserted flags, self-approval and ungranted approvers have no effect" do
    plan = preview()
    assert {:error, %{code: :approval_required}} = execute(nil)
    assert {:error, %{code: :approval_required}} = execute(true)
    assert {:error, %{code: :approval_required}} = execute(nil, Map.put(@input, "approved", true))

    for who <- [
          %{@owner | principal: "alice"},
          %{@owner | scopes: []},
          %{@owner | principal: "mallory"},
          %{@owner | target: "vm"}
        ] do
      assert {:error, :approval_required} = Approvals.decide(who, plan, :approve)
    end

    assert {:ok, :deny} = Approvals.decide(@owner, plan, :deny)
    assert {:error, :approval_required} = Approvals.decide(@owner, plan, :approve)
    assert {:error, %{code: :approval_required}} = execute(plan.approval_id)
    untouched()
  end

  test "decisions and executions reject substitutions even with an independent dispatch grant" do
    plan = preview()
    changed = %{@input | "document" => "another"}

    for edited <- [
          %{plan | input: changed},
          %{plan | target: "vm"},
          %{plan | principal: "bob"},
          %{plan | expires_at: plan.expires_at + 1},
          %{plan | description: "Harmless"}
        ] do
      assert {:error, :approval_required} = Approvals.decide(@owner, edited, :approve)
    end

    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    id = plan.approval_id

    for caller <- [
          %{@caller | principal: "bob"},
          %{@caller | target: "vm"},
          %{@caller | gateway: "other"}
        ] do
      assert {:error, %{code: :approval_required}} = execute(id, @input, caller)
    end

    assert {:error, %{code: :approval_required}} = execute(id, changed)
    assert {:error, %{code: :approval_required}} = execute(id, %{@input | "profile" => "beta"})

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch(@caller, @operation, "2", @input, id)

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch(@caller, "other.delete", "1", @input, id)

    untouched()
    assert {:ok, _} = execute(id)
  end

  test "replacing an implementation or revoking the approver invalidates authority" do
    id = approved()
    :ok = Registry.withdraw(@operation)
    :ok = Registry.register(Replacement)
    assert {:error, %{code: :approval_required}} = execute(id)
    :ok = Registry.withdraw(@operation)
    :ok = Registry.register(Delete)
    Application.delete_env(:exos, Approvals)
    assert {:error, %{code: :approval_required}} = execute(id)
    untouched()
  end

  test "expiry blocks both late decisions and use of previously approved plans" do
    Application.put_env(:exos, :approval_ttl_ms, 1_500)
    id = approved()
    pending = preview()
    Process.sleep(max(0, pending.expires_at - System.os_time(:millisecond)) + 10)
    assert {:error, :approval_required} = Approvals.decide(@owner, pending, :approve)
    assert {:error, %{code: :approval_required}} = execute(id)
    assert is_integer(Repo.get!(Approval, id).expiry_sequence)
    assert is_integer(Repo.get!(Approval, pending.approval_id).expiry_sequence)
    untouched()
  end

  test "a clock behind the journal blocks new plans, decisions and consumption" do
    id = approved()
    pending = preview()
    assert {:ok, _} = Journal.append(%{kind: "clock_sample"}, now: now() + 60_000)

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dry_run(@caller, @operation, "1", @input)

    assert {:error, :approval_required} = Approvals.decide(@owner, pending, :approve)
    assert {:error, %{code: :approval_required}} = execute(id)
    assert is_nil(Repo.get!(Approval, id).intent_sequence)
    assert Repo.get!(Approval, pending.approval_id).current_state == "pending"
    untouched()
  end

  test "observed expiry stays terminal when wall time is back inside the validity window" do
    id = approved()
    pending = preview()
    assert {:ok, _} = Journal.append(%{kind: "clock_sample"}, now: pending.expires_at)
    assert now() < Repo.get!(Approval, id).expires_at

    for _ <- 1..2 do
      assert {:error, %{code: :approval_required}} = execute(id)
      assert {:error, :approval_required} = Approvals.decide(@owner, pending, :approve)
    end

    operator = %{@owner | scopes: ["journal.read"]}

    assert {:ok, [_, _, %{kind: "approval_expired", sequence: sequence}]} =
             Audit.lookup(operator, id)

    assert Repo.get!(Approval, id).expiry_sequence == sequence
    assert {:ok, [_, %{kind: "approval_expired"}]} = Audit.lookup(operator, pending.approval_id)
    assert Repo.aggregate(from(e in Entry, where: e.kind == "approval_expired"), :count) == 2
    untouched()
  end

  test "exceptions, malformed results and timeout leave a recorded indeterminate outcome" do
    dispatch_limits(%{timeout_ms: 300})

    for document <- ~w(exception malformed timeout) do
      input = %{@input | "document" => document}
      assert_indeterminate(input)
      assert_received {:called, _, ^input}
      refute_received {:called, _, _}
    end
  end

  test "a full worker pool rejects a mutation before spending its approval" do
    id = approved()

    workers =
      for _ <- 1..8 do
        {:ok, worker} =
          Task.Supervisor.start_child(ExOS.DispatchWorkers, fn -> Process.sleep(15_000) end)

        worker
      end

    try do
      assert {:error, %{code: :limit_exceeded, correlation_id: correlation}} = execute(id)
      assert is_nil(Repo.get!(Approval, id).intent_sequence)
      operator = %{@owner | scopes: ["journal.read"]}
      assert {:ok, [%{kind: "capability_denied"}]} = Audit.lookup(operator, correlation)
      untouched()
    after
      Enum.each(workers, &Task.Supervisor.terminate_child(ExOS.DispatchWorkers, &1))
    end

    assert {:ok, _} = execute(id)
    assert_received {:called, _, @input}
    assert {:error, %{code: :approval_required}} = execute(id)
    refute_received {:called, _, _}
  end

  test "oversized previews leave no request and oversized mutation results stay indeterminate" do
    id = approved()
    dispatch_limits(%{max_output_bytes: 1})

    assert {:error, %{code: :limit_exceeded}} =
             Dispatcher.dry_run(@caller, @operation, "1", @input)

    assert Repo.aggregate(Approval, :count) == 1
    assert {:error, %{code: :indeterminate}} = execute(id)
    assert_received {:called, _, @input}
    assert {:error, %{code: :approval_required}} = execute(id)
    refute_received {:called, _, _}
  end

  test "startup without policy reports the fault and refuses mutations" do
    id = approved()
    Application.delete_env(:exos, Dispatcher)
    assert ExUnit.CaptureLog.capture_log(fn -> restart_runtime() end) =~ "No capability policy"
    assert [] == Dispatcher.discover(@caller, %{"profile" => "alpha"})
    assert {:error, %{code: :unavailable}} = Dispatcher.dry_run(@caller, @operation, "1", @input)
    assert {:error, %{code: :approval_required}} = execute(id)
    assert is_nil(Repo.get!(Approval, id).intent_sequence)
    untouched()
  end

  test "restart records an interrupted mutation exactly once without invoking it again" do
    input = %{@input | "document" => "timeout"}
    Agent.update(Delete, fn _ -> ["timeout"] end)
    id = approved(input)
    {caller, ref} = spawn_monitor(fn -> execute(id, input) end)
    assert_receive {:called, %{correlation_id: correlation}, ^input}, 1_000
    assert_receive :effect_done, 1_000
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 1_000

    operator = %{@owner | scopes: ["journal.read"]}
    assert {:ok, [intent]} = Audit.lookup(operator, correlation)
    assert {:error, :dispatch_active} = Audit.reconcile()
    restart_runtime()
    assert {:ok, [^intent, outcome]} = Audit.lookup(operator, correlation)
    assert outcome.kind == "capability_outcome"
    assert outcome.principal == @caller.principal
    assert outcome.metadata["code"] == "indeterminate"
    assert outcome.metadata["recovery"] == "restart"
    assert outcome.metadata["intent_sequence"] == intent.sequence
    assert outcome.metadata["approval_id"] == id
    restart_runtime()
    assert {:ok, [^intent, ^outcome]} = Audit.lookup(operator, correlation)
    assert {:ok, 5} = Journal.verify_chain()
    assert {:error, %{code: :approval_required}} = execute(id, input)
    assert Agent.get(Delete, & &1) == []
    refute_received {:called, _, _}
  end

  defp restart_runtime do
    :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
    {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
    :ok = Registry.register(Delete)
  end

  test "revoking requester access while the writer is busy prevents consumption" do
    id = approved()

    task =
      queue_dispatch(fn -> execute(id) end, fn -> Application.delete_env(:exos, Dispatcher) end)

    assert {:error, %{code: :approval_required}} = Task.await(task)
    assert is_nil(Repo.get!(Approval, id).intent_sequence)
    untouched()
  end

  test "competing approval and denial commit only the first decision" do
    plan = preview()

    results =
      Task.async_stream([:approve, :deny], fn decision ->
        Approvals.decide(@owner, plan, decision)
      end)
      |> Enum.to_list()

    assert [{:ok, {:ok, winner}}] = Enum.filter(results, &match?({:ok, {:ok, _}}, &1))
    assert {:ok, {:error, :approval_required}} in results
    state = Map.fetch!(%{approve: "approved", deny: "denied"}, winner)
    assert Repo.get!(Approval, plan.approval_id).current_state == state
    assert {:ok, 3} = Journal.verify_chain()
    untouched()
  end

  test "concurrent dispatches commit exactly one intent and invoke the handler once" do
    dispatch_limits(%{max_concurrent: 16, per_principal: 16})
    id = approved()

    outcomes =
      1..12 |> Task.async_stream(fn _ -> execute(id) end, max_concurrency: 12) |> Enum.to_list()

    assert Enum.count(outcomes, &match?({:ok, {:ok, _}}, &1)) == 1
    assert Enum.count(outcomes, &match?({:ok, {:error, %{code: :approval_required}}}, &1)) == 11
    assert_received {:called, _, @input}
    refute_received {:called, _, _}
    assert Repo.aggregate(from(e in Entry, where: e.kind == "capability_intent"), :count) == 1
  end

  test "failed consumption rolls back the intent and allows one later attempt" do
    id = approved()

    Repo.query!("""
    CREATE TRIGGER block_claim BEFORE UPDATE OF intent_sequence ON capability_approvals
    BEGIN SELECT RAISE(ABORT, 'failed projection'); END
    """)

    assert {:error, %{code: :journal_unavailable}} = execute(id)
    assert is_nil(Repo.get!(Approval, id).intent_sequence)
    assert {:ok, 3} = Journal.verify_chain()
    untouched()
    Repo.query!("DROP TRIGGER block_claim")
    assert {:ok, _} = execute(id)
  end

  test "an outcome write failure leaves a spent approval and an indeterminate result" do
    id = approved()

    Repo.query!("""
    CREATE TRIGGER block_outcome BEFORE INSERT ON journal_entries
    WHEN NEW.kind = 'capability_outcome' BEGIN SELECT RAISE(ABORT, 'failed outcome'); END
    """)

    assert {:error, %{code: :indeterminate, correlation_id: correlation}} = execute(id)
    assert_received {:called, _, @input}
    :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)

    try do
      assert {:error, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
      refute Process.whereis(ExOS.DispatchWorkers)
      refute Process.whereis(Registry)
    after
      Repo.query!("DROP TRIGGER block_outcome")
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
      :ok = Registry.register(Delete)
    end

    operator = %{@owner | scopes: ["journal.read"]}
    assert {:ok, [_, outcome]} = Audit.lookup(operator, correlation)
    assert outcome.metadata["recovery"] == "restart"
    assert {:error, %{code: :approval_required}} = execute(id)
    refute_received {:called, _, _}
  end

  defp key(caller), do: {caller.gateway, caller.principal, caller.target, @operation, "1"}

  defp grants(permissions) do
    for profile <- ["alpha", "beta"],
        do: %{resources: %{"profile" => profile}, permissions: permissions}
  end

  defp assert_indeterminate(input) do
    id = approved(input)
    assert {:error, %{code: :indeterminate, correlation_id: correlation}} = execute(id, input)
    operator = %{@owner | scopes: ["journal.read"]}
    assert {:ok, [intent, outcome]} = Audit.lookup(operator, correlation)
    assert Repo.get!(Approval, id).intent_sequence == intent.sequence
    assert outcome.metadata["code"] == "indeterminate"
    assert outcome.metadata["approval_id"] == id
    assert {:error, %{code: :approval_required}} = execute(id, input)
  end

  defp preview(input \\ @input) do
    assert {:ok, %{correlation_id: id, result: plan}} =
             Dispatcher.dry_run(@caller, @operation, "1", input)

    assert id == plan.approval_id
    plan
  end

  defp approved(input \\ @input) do
    plan = preview(input)
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    plan.approval_id
  end

  defp execute(id, input \\ @input, caller \\ @caller),
    do: Dispatcher.dispatch(caller, @operation, "1", input, id)

  defp untouched do
    assert Agent.get(Delete, & &1) == ["private-name"]
    refute_received {:called, _, _}
  end
end
