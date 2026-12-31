defmodule ExOS.GovernedDispatchTest do
  @moduledoc """
  The deployment policy at discovery, approval and admission. The provider is a
  fixture, so no submission to a real one is claimed here.
  """
  use ExOS.DataCase, async: false

  import ExOS.PolicyFixtures, only: [target: 0]

  alias ExOS.{CanonicalJSON, Capability, Catalog, Dispatcher, GovernedFixture, Journal, Policy}
  alias ExOS.Capability.{Approval, Approvals, Audit, Budget, Governance, Registry}
  alias ExOS.GovernedFixture.{Read, Write}
  alias ExOS.Journal.{Entry, Replay, Visibility, Writer}
  alias ExOS.Policy.{Authority, Store}
  alias ExOS.PolicyFixtures
  alias Teals.MLDSA65

  defmodule Core do
    def descriptor do
      ExOS.GovernedFixture.descriptor("fixture.status", "incus.read") |> Map.delete(:governed)
    end

    defdelegate execute(context, input), to: ExOS.GovernedFixture
  end

  defmodule Unmarked do
    def descriptor, do: Map.delete(Read.descriptor(), :governed)
    def plan(_, _), do: {:error, :failed}
    def execute(_, _), do: {:error, :failed}
  end

  defmodule Planless do
    def descriptor, do: Read.descriptor()
    def execute(_, _), do: {:error, :failed}
  end

  defmodule Misdeclared do
    def descriptor, do: %{Read.descriptor() | governed: false}
    def plan(_, _), do: {:error, :failed}
    def execute(_, _), do: {:error, :failed}
  end

  @input %{"project" => "agents", "name" => "private-name"}
  @scopes ["incus.read", "incus.write"]
  @agent %{gateway: "macus", principal: "agent:claude", target: "exos-vz-1", scopes: @scopes}
  @owner %{@agent | principal: "owner", scopes: ["approvals.decide"]}
  @hour 3_600_000

  setup do
    provision_reader()
    start_supervised!({GovernedFixture, self()})
    clock = :atomics.new(1, signed: true)
    Process.put(:clock, clock)
    for module <- [Read, Write, Core], do: :ok = Registry.register(module)
    keys = [Dispatcher, Approvals, Audit, Governance]
    previous = for key <- keys, do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for id <- ["fixture.status" | GovernedFixture.operations()], do: Registry.withdraw(id)

      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end
    end)

    operations = [
      {"fixture.status", "incus.read"},
      {"fixture.inspect", "incus.read"}
    ]

    Application.put_env(
      :exos,
      Dispatcher,
      for principal <- ["agent:claude", "agent:pi"], {id, scope} <- operations, into: %{} do
        {{"macus", principal, target(), id, "1"}, host_grant([scope])}
      end
    )

    Application.put_env(
      :exos,
      Approvals,
      for principal <- ["owner", "deputy"], into: %{} do
        {{"macus", principal, target(), "fixture.create", "1"}, host_grant(["approvals.decide"])}
      end
    )

    Application.put_env(:exos, Audit, %{{"macus", "owner", target()} => ["journal.read"]})
  end

  defp host_grant(permissions),
    do: [%{permissions: permissions, resources: %{"project" => "agents"}}]

  # The store's clock runs `offset` ms away from the real one.
  defp shift(ms), do: :atomics.put(Process.get(:clock), 1, ms)

  defp start(options) do
    clock = Process.get(:clock)
    now = fn -> System.os_time(:millisecond) + :atomics.get(clock, 1) end
    # A baseline opens its projects itself.
    if options[:mode] != :baseline, do: GovernedFixture.allow_writes(["agents"])
    start_supervised!({Store, Keyword.put(options, :clock, now)})
  end

  defp baseline(overrides \\ %{}) do
    start(mode: :baseline, issuer: "macus", target: target())
    {:ok, :activated} = Store.activate(GovernedFixture.document("baseline", overrides))
    {:ok, :activated} = owner_grants(1)
    :ok
  end

  defp expire_baseline(projects) do
    grants = for project <- projects, do: GovernedFixture.grant(%{"namespaces" => [project]})
    expires = System.os_time(:millisecond) + @hour
    fields = %{"revision" => 2, "grants" => grants, "expires_at" => expires}
    assert {:ok, :activated} = Store.activate(GovernedFixture.document("baseline", fields))
    shift(@hour)
    assert {:error, :policy_not_valid} = Store.current()
    bindings = for project <- projects, do: %{"project" => project}
    assert Capability.Policy.bindings(@agent, Write.descriptor()) == bindings
  end

  defp standalone(issuer \\ "operator") do
    start(mode: :standalone, issuer: issuer, target: target())

    {:ok, :activated} =
      Store.activate(GovernedFixture.document("standalone", %{"issuer" => issuer}))

    :ok
  end

  defp owner_grants(revision, overrides \\ %{}) do
    "owner_grants"
    |> GovernedFixture.document(Map.put(overrides, "revision", revision))
    |> Store.activate_owner_grants("owner")
  end

  defp withdraw(revision \\ 2), do: owner_grants(revision, %{"grants" => []})

  # The identity as the journal spells it.
  defp identity do
    {:ok, policy} = Store.current()
    Map.new(Policy.identity(policy), fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp propose, do: Dispatcher.dry_run(@agent, "fixture.create", "1", @input)

  defp approved do
    {:ok, %{result: plan}} = propose()
    {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    assert_received {:planned, _}
    plan.approval_id
  end

  defp create(approval), do: Dispatcher.dispatch(@agent, "fixture.create", "1", @input, approval)
  defp inspect_one, do: Dispatcher.dispatch(@agent, "fixture.inspect", "1", @input)
  defp status, do: Dispatcher.dispatch(@agent, "fixture.status", "1", @input)

  defp entries(kind) do
    for e <- Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence),
        do: Journal.metadata(e)
  end

  defp denial, do: List.last(entries("capability_denied"))

  defp until(fun, attempts \\ 400) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(5) && until(fun, attempts - 1)
    end
  end

  defp visible do
    {:ok, %{operations: listed}} = Catalog.list(@agent)
    ids = Enum.map(listed, & &1.operation_id)

    assert ids ==
             Enum.map(Dispatcher.discover(@agent, %{"project" => "agents"}), & &1.operation_id)

    for id <- ["fixture.status" | GovernedFixture.operations()] do
      {:ok, %{results: hits}} = Catalog.search(@agent, %{"query" => id})
      assert Enum.map(hits, & &1.operation_id) == Enum.filter([id], &(&1 in ids))
      assert match?({:ok, _}, Dispatcher.describe(@agent, id)) == id in ids
    end

    ids
  end

  test "a governed capability has to declare itself and resolve its plan" do
    Registry.withdraw("fixture.inspect")

    for module <- [Unmarked, Planless, Misdeclared],
        do: assert({:error, :invalid_capability} = Registry.register(module))

    refute Capability.valid?(%{Read.descriptor() | governed: false})
    assert :ok = Registry.register(Read)
  end

  test "a governed operation without its plan is never treated as a core one" do
    baseline()
    now = System.os_time(:millisecond)
    refused = {:error, {:policy, :unavailable, %{"policy_reason" => "plan_unavailable"}}}
    assert Governance.admit(Read.descriptor(), nil, nil, now) == refused
    assert Governance.propose(Write.descriptor(), nil, now) == refused
    assert Governance.admit(Core.descriptor(), nil, nil, now) == {:ok, %{}}
  end

  describe "the recorded identity" do
    test "names both revisions and the effective digest from request to outcome" do
      baseline()

      assert %{"baseline_revision" => 1, "owner_grants_revision" => 1, "digest" => "sha256:" <> _} =
               first = identity()

      id = approved()
      assert {:ok, %{result: %{"done" => true}}} = create(id)
      assert_received {:called, _, @input}

      for kind <- ~w(approval_requested approval_decided capability_intent capability_outcome),
          do: assert([%{"policy" => ^first}] = entries(kind))

      # A narrower grant still covers the call. Each decision names its own policy.
      grant =
        GovernedFixture.grant(%{"config_keys" => ["limits.cpu", "limits.memory"], "id" => "b"})

      {:ok, :activated} = owner_grants(2, %{"grants" => [grant]})
      second = identity()
      assert %{"baseline_revision" => 1, "owner_grants_revision" => 2} = second
      assert second["digest"] != first["digest"]
      assert {:ok, _} = create(approved())
      assert [%{"policy" => ^first}, %{"policy" => ^second}] = entries("capability_intent")

      # Operators see it, and nothing in the metadata names what the plan touches.
      operator = %{@owner | scopes: ["journal.read"]}
      [%{"correlation_id" => correlation} | _] = entries("capability_intent")
      assert {:ok, [intent, outcome]} = Audit.lookup(operator, correlation)
      assert intent.metadata["policy"] == first and outcome.metadata["policy"] == first
      for e <- Repo.all(Entry), do: refute(e.metadata =~ "agents" or e.metadata =~ "private-name")
      assert {intent.namespace, outcome.namespace} == {"agents", "agents"}
    end

    test "names the issuer, revision and digest in standalone mode" do
      standalone()
      assert {:ok, _} = inspect_one()
      # A read that nothing recorded before has it in its intent and its outcome.
      called =
        Repo.all(from e in Entry, where: e.kind in ["capability_intent", "capability_outcome"])

      assert Enum.map(called, & &1.namespace) == ["agents", "agents"]
      {:ok, policy} = Store.current()
      [%{digest: digest}] = policy.layers

      assert [
               %{
                 "policy" =>
                   %{"issuer" => "operator", "revision" => 1, "digest" => ^digest} = named
               }
             ] =
               entries("capability_intent")

      assert map_size(named) == 3
      assert [%{"policy" => ^named, "code" => "ok"}] = entries("capability_outcome")
    end

    test "is absent from core calls and from entries written before it existed" do
      assert {:ok, %{correlation_id: core}} = status()
      baseline()
      assert {:ok, _} = create(approved())
      {:ok, _} = status()

      for kind <- ["capability_intent", "capability_outcome"] do
        assert [old, governed, new] = entries(kind)
        assert is_map_key(governed, "policy")
        refute is_map_key(old, "policy") or is_map_key(new, "policy")
      end

      operator = %{@owner | scopes: ["journal.read"]}
      assert {:ok, [intent, _]} = Audit.lookup(operator, core)
      refute is_map_key(intent.metadata, "policy")
      assert {:ok, tip} = Journal.verify_chain()
      assert {:ok, ^tip} = Replay.verify()
      assert {:ok, ^tip} = Replay.rebuild()
    end
  end

  describe "the final check" do
    test "an expired approval stays expired without another call to the planner" do
      baseline()
      id = approved()
      expiry = Repo.get!(Approval, id).expires_at
      assert {:ok, _} = Journal.append(%{kind: "clock_sample"}, now: expiry)

      for _ <- 1..2, do: assert({:error, %{code: :approval_required}} = create(id))
      assert Repo.get!(Approval, id).current_state == "expired"
      assert [%{"approval_id" => ^id}] = entries("approval_expired")
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "an unverified approval never calls the planner or the operation" do
      baseline()
      {:ok, %{result: pending}} = propose()
      assert_received {:planned, _}
      id = approved()

      for invalid <- [ExOS.UUIDv7.generate(), pending.approval_id, "anything"] do
        assert {:error, %{code: :approval_required}} = create(invalid)
        refute_received {:planned, _}
      end

      for {caller, input} <- [
            {%{@agent | principal: "agent:pi"}, @input},
            {%{@agent | gateway: "opsmaru"}, @input},
            {@agent, %{@input | "project" => "builds"}},
            {@agent, %{@input | "name" => "different-name"}},
            {%{@agent | scopes: []}, @input}
          ] do
        assert {:error, %{code: :approval_required}} =
                 Dispatcher.dispatch(caller, "fixture.create", "1", input, id)

        refute_received {:planned, _}
      end

      refute_received {:called, _, _}
      assert entries("capability_intent") == []
      assert {:ok, _} = create(id)
      assert_received {:planned, _}
      assert_received {:called, _, _}
      assert {:error, %{code: :approval_required}} = create(id)
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "a closed namespace records the baseline on a dry run and a valid local approval" do
      baseline()
      id = approved()
      other = GovernedFixture.grant(%{"namespaces" => ["builds"]})
      closed = GovernedFixture.document("baseline", %{"revision" => 2, "grants" => [other]})
      assert {:ok, :activated} = Store.activate(closed)
      policy = identity()

      for attempt <- [fn -> create(id) end, &propose/0, fn -> create(nil) end] do
        assert {:error, %{code: :unavailable, correlation_id: correlation}} = attempt.()

        assert %{
                 "correlation_id" => ^correlation,
                 "policy" => ^policy,
                 "policy_layer" => "baseline",
                 "policy_reason" => "not_granted"
               } = denial()
      end

      assert Repo.get!(Approval, id).current_state == "approved"
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "an expired baseline gives the same reason inside and outside its stored namespaces" do
      baseline()
      expire_baseline(["builds"])

      for project <- ["builds", "agents"] do
        input = %{@input | "project" => project}

        assert {:error, %{code: :unavailable, correlation_id: correlation} = response} =
                 Dispatcher.dry_run(@agent, "fixture.create", "1", input)

        assert map_size(response) == 2

        assert %{"correlation_id" => ^correlation, "policy_reason" => "policy_not_valid"} =
                 denied = denial()

        refute Map.has_key?(denied, "policy_layer")
        refute Map.has_key?(denied, "policy")
      end

      assert length(entries("capability_denied")) == 2
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    for projects <- [[], ["builds"]] do
      test "an expired baseline listing #{inspect(projects)} checks scope and approval first" do
        baseline()
        id = approved()
        expire_baseline(unquote(projects))
        unscoped = %{@agent | scopes: ["incus.read"]}

        assert {:error, %{code: :unavailable}} =
                 Dispatcher.dry_run(unscoped, "fixture.create", "1", @input)

        assert {:error, %{code: :approval_required}} = create(ExOS.UUIDv7.generate())
        assert length(entries("capability_denied")) == 2

        for denied <- entries("capability_denied") do
          refute Map.has_key?(denied, "policy_reason")
          refute Map.has_key?(denied, "policy_layer")
          refute Map.has_key?(denied, "policy")
        end

        assert {:error, %{code: :unavailable, correlation_id: correlation}} = create(id)

        assert %{"correlation_id" => ^correlation, "policy_reason" => "policy_not_valid"} =
                 denial()

        assert Repo.get!(Approval, id).current_state == "approved"
        assert length(entries("capability_denied")) == 3
        assert entries("capability_intent") == []
        refute_received {:planned, _}
        refute_received {:called, _, _}
      end
    end

    test "closure before the first recorded plan names the baseline even without any grants" do
      baseline()
      step = %{operation_id: "fixture.create", contract_version: "1", input: @input}
      receipt = %{id: ExOS.UUIDv7.generate(), deadline: System.os_time(:millisecond) + 30_000}
      assert Capability.Policy.bindings(@agent, Write.descriptor()) == [%{"project" => "agents"}]
      closed = GovernedFixture.document("baseline", %{"revision" => 2, "grants" => []})
      assert {:ok, :activated} = Store.activate(closed)
      policy = identity()

      assert {:error, %{code: :unavailable, reason: "not_permitted"}} =
               Dispatcher.propose_recorded(@agent, step, receipt)

      assert %{
               "policy" => ^policy,
               "policy_layer" => "baseline",
               "policy_reason" => "operation_not_granted"
             } = denial()

      assert denial()["correlation_id"] == receipt.id
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "closing a project keeps missing scopes and unverified approvals opaque" do
      baseline()
      id = approved()
      closed = GovernedFixture.document("baseline", %{"revision" => 2, "grants" => []})
      assert {:ok, :activated} = Store.activate(closed)
      unscoped = %{@agent | scopes: ["incus.read"]}

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dry_run(unscoped, "fixture.create", "1", @input)

      for {caller, input, approval} <- [
            {unscoped, @input, id},
            {@agent, @input, ExOS.UUIDv7.generate()},
            {@agent, %{@input | "name" => "other"}, id},
            {%{@agent | principal: "agent:pi"}, @input, id}
          ] do
        assert {:error, %{code: :approval_required}} =
                 Dispatcher.dispatch(caller, "fixture.create", "1", input, approval)
      end

      assert length(entries("capability_denied")) == 5

      for denied <- entries("capability_denied") do
        refute Map.has_key?(denied, "policy")
        refute Map.has_key?(denied, "policy_reason")
      end

      assert Repo.get!(Approval, id).current_state == "approved"
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "denies after the owner withdraws the grant, while the baseline stays fixed" do
      baseline()
      %{"digest" => before} = identity()
      id = approved()
      {:ok, :activated} = withdraw()
      assert {:error, %{code: :unavailable, correlation_id: correlation}} = create(id)
      refute_received {:planned, _}
      refute_received {:called, _, _}

      assert %{
               "correlation_id" => ^correlation,
               "code" => "unavailable",
               "policy_reason" => "operation_not_granted",
               "policy_layer" => "owner_grants",
               "policy" => %{
                 "baseline_revision" => 1,
                 "owner_grants_revision" => 2,
                 "digest" => digest
               }
             } = denial()

      assert digest == identity()["digest"] and digest != before
      assert entries("capability_intent") == []

      # The approval is unspent, so granting it again admits the same call.
      {:ok, :activated} = owner_grants(3)
      assert {:ok, _} = create(id)
      assert [%{"policy" => %{"owner_grants_revision" => 3}}] = entries("capability_intent")
    end

    test "the operation can stay open while the caller loses this namespace" do
      wide = GovernedFixture.grant(%{"namespaces" => ["agents", "builds"]})
      baseline(%{"grants" => [wide]})
      id = approved()
      other = GovernedFixture.grant(%{"namespaces" => ["builds"]})
      {:ok, :activated} = owner_grants(2, %{"grants" => [other]})

      assert {:error, %{code: :unavailable}} = create(id)
      assert %{"policy_layer" => "owner_grants", "policy_reason" => "not_granted"} = denial()
      refute_received {:planned, _}
      refute_received {:called, _, _}
      assert entries("capability_intent") == []
    end

    test "a withdrawn approver cannot send a previously approved plan for resolution again" do
      baseline()
      id = approved()
      {:ok, :activated} = owner_grants(2, %{"approvers" => []})
      assert {:error, %{code: :approval_required}} = create(id)
      assert %{"policy_reason" => "approval_not_valid"} = denial()
      refute_received {:planned, _}
      refute_received {:called, _, _}
      assert entries("capability_intent") == []
    end

    test "counts an activation that commits while the call waits for the journal" do
      baseline()
      id = approved()
      writer = Process.whereis(Writer)
      :ok = :sys.suspend(writer)

      {activation, call} =
        try do
          activation = Task.async(fn -> withdraw() end)
          wait_for_intent(writer, Process.whereis(Store), 200)
          call = Task.async(fn -> create(id) end)
          wait_for_intent(writer, call.pid, 200)
          {activation, call}
        after
          :sys.resume(writer)
        end

      assert {:ok, :activated} = Task.await(activation)
      assert {:error, %{code: :unavailable}} = Task.await(call)
      # The early check had passed: the plan was resolved under the old policy.
      assert_received {:planned, _}
      refute_received {:called, _, _}
      assert %{"policy" => %{"owner_grants_revision" => 2}} = denial()
    end

    test "completes an admitted call under its own policy when another activates" do
      baseline()
      first = identity()
      id = approved()
      budget = Process.whereis(Budget)

      # Hold the worker between the committed intent and the provider.
      task =
        queue_dispatch(fn -> create(id) end, fn -> :ok = :sys.suspend(budget) end)

      try do
        until(fn -> entries("capability_intent") != [] end)
        assert {:ok, :activated} = withdraw()
        assert %{"owner_grants_revision" => 2} = identity()
        refute_received {:called, _, _}
      after
        :sys.resume(budget)
      end

      assert {:ok, %{result: %{"done" => true}}} = Task.await(task)
      assert_received {:called, _, @input}
      assert [%{"policy" => ^first, "code" => "ok"}] = entries("capability_outcome")
      assert entries("capability_denied") == []

      # The next one falls under the new policy.
      assert {:error, %{code: :unavailable}} = propose()
      assert %{"policy" => %{"owner_grants_revision" => 2}} = denial()
    end

    test "refuses a plan that changed after the approval, or that nobody approved" do
      baseline()
      id = approved()
      digest = "sha256:" <> String.duplicate("f", 64)
      GovernedFixture.resolve_with(&{:ok, %{&1 | plan_digest: digest}})
      assert {:error, %{code: :approval_required}} = create(id)
      GovernedFixture.resolve_with(&{:ok, %{&1 | profiles: []}})
      assert {:error, %{code: :approval_required}} = create(id)
      refute_received {:called, _, _}
      GovernedFixture.resolve_with(&{:ok, &1})
      flush()
      assert {:error, %{code: :approval_required}} = create(nil)
      refute_received {:planned, _}
      assert {:ok, _} = create(id)
    end

    test "ends an approval with the policy installation it was given under" do
      standalone()
      id = approved()
      {:ok, %{result: pending}} = propose()
      assert_received {:planned, _}
      stop_supervised!(Store)
      standalone("successor")

      assert {:error, %{code: :approval_required}} = create(id)
      refute_received {:planned, _}

      assert %{"policy_reason" => "approval_not_valid", "policy" => %{"issuer" => "successor"}} =
               denial()

      # Neither can a request from before the change be decided now.
      assert {:error, :approval_required} = Approvals.decide(@owner, pending, :approve)
      refute_received {:called, _, _}
      assert {:ok, _} = create(approved())
    end
  end

  describe "a hold between approval and admission" do
    setup do
      # Only documents with a validity window depend on the clock.
      baseline(%{"expires_at" => System.os_time(:millisecond) + @hour})
      {:ok, approval: approved()}
    end

    test "stops the call while the clock is behind and after it recovers", %{approval: id} do
      shift(-@hour)
      assert {:error, %{code: :unavailable}} = create(id)
      assert %{"policy_reason" => "clock_unreliable"} = refused = denial()
      refute is_map_key(refused, "policy")
      shift(0)
      :sys.get_state(Store)
      assert {:error, %{code: :unavailable}} = create(id)
      assert %{"policy_reason" => "clock_unreliable"} = denial()
      refute_received {:planned, _}
      refute_received {:called, _, _}
      assert "fixture.create" not in visible()

      # The provisioner's refresh ends the hold, and the approval still counts.
      bytes = GovernedFixture.document("baseline", %{"revision" => 2})
      assert {:ok, :activated} = Store.activate(bytes)
      assert {:ok, _} = create(id)
      assert [%{"policy" => %{"baseline_revision" => 2}}] = entries("capability_intent")
    end

    test "stops a call that already waits for the journal", %{approval: id} do
      task = queue_dispatch(fn -> create(id) end, fn -> shift(-@hour) end)
      assert {:error, %{code: :unavailable}} = Task.await(task)
      assert_received {:planned, _}
      refute_received {:called, _, _}
      assert %{"policy_reason" => "clock_unreliable"} = denial()
    end

    test "stops an expired policy", %{approval: id} do
      shift(@hour)
      assert {:error, %{code: :unavailable}} = create(id)
      assert %{"policy_reason" => "policy_not_valid"} = denial()
    end
  end

  defp assert_opaque_with_or_without_host_entry do
    id = ExOS.UUIDv7.generate()

    for configured <- [false, true] do
      if configured,
        do: GovernedFixture.allow_writes(["agents"]),
        else: Application.delete_env(:exos, Governance)

      assert {:error, %{code: :approval_required, correlation_id: correlation}} = create(id)

      assert %{"correlation_id" => ^correlation, "code" => "approval_required"} =
               denied = denial()

      refute Map.has_key?(denied, "policy_reason")
      refute Map.has_key?(denied, "policy_layer")
      refute Map.has_key?(denied, "policy")
    end

    assert entries("capability_intent") == []
    refute_received {:planned, _}
    refute_received {:called, _, _}
  end

  test "an expired standalone policy stays opaque without proof of approval" do
    start(mode: :standalone, issuer: "operator", target: target())
    expires = System.os_time(:millisecond) + @hour
    document = GovernedFixture.document("standalone", %{"expires_at" => expires})
    assert {:ok, :activated} = Store.activate(document)
    id = approved()
    shift(@hour)
    assert {:error, :policy_not_valid} = Store.current()
    assert_opaque_with_or_without_host_entry()
    assert {:error, %{code: :unavailable}} = create(id)
    assert %{"policy_reason" => "policy_not_valid"} = denial()
    assert Repo.get!(Approval, id).current_state == "approved"
    refute_received {:planned, _}
    refute_received {:called, _, _}
  end

  test "an enrolled host refuses an approved call until a required refresh succeeds" do
    {public, private} = keypair()

    start(
      mode: :enrolled,
      issuer: "opsmaru",
      target: target(),
      generation: 3,
      keys: %{"k1" => public}
    )

    central = fn revision ->
      bytes = GovernedFixture.document("central", %{"revision" => revision})
      {:ok, signature} = MLDSA65.sign(private, Authority.policy_message(bytes))
      {:ok, %{digest: digest}} = Policy.Document.parse(bytes)
      {:ok, :activated} = Store.activate(bytes, %{key_id: "k1", signature: signature})
      digest
    end

    confirm = fn revision, digest ->
      {:ok, challenge} = Store.challenge()
      issued = System.os_time(:millisecond)
      answer = %{"revision" => revision, "digest" => digest, "issued_at" => issued}
      payload = challenge |> Map.merge(answer) |> CanonicalJSON.encode!()
      {:ok, signature} = MLDSA65.sign(private, Authority.confirmation_message(payload))
      Store.confirm(payload, %{key_id: "k1", signature: signature})
    end

    digest = central.(1)
    :ok = confirm.(1, digest)
    id = approved()
    assert [%{"policy_generation" => 3, "policy" => named}] = entries("approval_decided")
    assert named == %{"issuer" => "opsmaru", "revision" => 1, "digest" => digest}

    # The authority names a revision this host does not have.
    assert {:error, :policy_superseded} = confirm.(2, digest)
    assert_opaque_with_or_without_host_entry()
    assert {:error, %{code: :unavailable}} = create(id)
    assert %{"policy_reason" => reason} = refused = denial()
    assert reason == Atom.to_string(elem(Store.current(), 1))
    refute is_map_key(refused, "policy")
    refute_received {:planned, _}
    refute_received {:called, _, _}

    :ok = confirm.(2, central.(2))
    assert {:ok, _} = create(id)
    assert [%{"policy" => %{"revision" => 2}}] = entries("capability_intent")
  end

  describe "without a usable policy" do
    test "a missing policy mode never enables host entries for a governed write" do
      GovernedFixture.allow_writes(["agents"])
      assert Store.mode() == nil
      assert Capability.Policy.bindings(@agent, Write.descriptor()) == []

      refute Capability.Policy.requester_granted?(@agent, Write.descriptor(), %{
               "project" => "agents"
             })

      assert {:error, %{code: :unavailable}} = propose()
      assert %{"policy_reason" => "policy_unconfigured"} = denial()
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "a missing scope hides the policy failure, including from a call with an approval" do
      caller = %{@agent | scopes: ["incus.read"]}
      id = ExOS.UUIDv7.generate()

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dry_run(caller, "fixture.create", "1", @input)

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(caller, "fixture.create", "1", @input)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(caller, "fixture.create", "1", @input, id)

      denials = entries("capability_denied")
      assert Enum.map(denials, & &1["code"]) == ~w(unavailable unavailable approval_required)

      for denied <- denials do
        refute is_map_key(denied, "policy_reason")
        refute is_map_key(denied, "policy")
      end

      # With the scope, the very same operation still records why its policy failed.
      assert {:error, %{code: :unavailable}} = create(id)
      assert %{"policy_reason" => "policy_unconfigured"} = denial()
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:called, _, _}
    end

    test "governed operations disappear and are refused, and a core read still runs" do
      assert visible() == ["fixture.status"]
      assert {:error, %{code: :unavailable}} = inspect_one()
      assert {:error, %{code: :unavailable}} = propose()
      assert {:error, %{code: :unavailable}} = create(nil)
      assert {:error, %{code: :unavailable}} = create(ExOS.UUIDv7.generate())
      denials = entries("capability_denied")
      assert length(denials) == 4

      for denied <- denials do
        assert denied["policy_reason"] == "policy_unconfigured"
        refute is_map_key(denied, "policy")
      end

      refute_received {:planned, _}
      refute_received {:called, _, _}
      assert {:ok, %{result: %{"done" => true}}} = status()

      start(mode: :baseline, issuer: "macus", target: target())
      assert visible() == ["fixture.status"]
      assert {:error, %{code: :unavailable}} = inspect_one()
      assert %{"policy_reason" => "policy_incomplete"} = denial()
    end

    test "discovery follows each activation and shows only what the policy lists" do
      baseline()
      all = ["fixture.create", "fixture.inspect", "fixture.status"]
      assert visible() == all

      # The host grants this caller the same operations. No document lists it.
      other = %{@agent | principal: "agent:pi"}
      assert {:ok, %{operations: [%{operation_id: "fixture.status"}]}} = Catalog.list(other)

      reads = GovernedFixture.grant(%{"operations" => ["fixture.inspect"]})
      {:ok, :activated} = owner_grants(2, %{"grants" => [reads]})
      assert visible() == ["fixture.inspect", "fixture.status"]
      {:ok, :activated} = withdraw(3)
      assert visible() == ["fixture.status"]
      assert {:error, %{code: :unavailable}} = inspect_one()
      {:ok, :activated} = owner_grants(4)
      assert visible() == all
      stop_supervised!(Store)
      assert visible() == ["fixture.status"]
    end
  end

  test "an agent that the owner names later finds and runs what both documents allow" do
    # The host lets every caller here do the same, so only the policy tells them apart.
    grants = Application.get_env(:exos, Dispatcher)
    behind = for {key, grant} <- grants, into: %{}, do: {put_elem(key, 0, "opsmaru"), grant}
    Application.put_env(:exos, Dispatcher, Map.merge(grants, behind))

    ids = fn caller ->
      {:ok, %{operations: operations}} = Catalog.list(caller)
      Enum.map(operations, & &1.operation_id)
    end

    open = PolicyFixtures.open_grant(%{"operations" => GovernedFixture.operations()})
    baseline(%{"grants" => [GovernedFixture.grant(), Map.put(open, "id", "new-agents")]})
    new = %{@agent | principal: "agent:pi"}
    elsewhere = %{new | gateway: "opsmaru"}
    assert ids.(new) == ["fixture.status"]

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dry_run(new, "fixture.create", "1", @input)

    assert %{"policy_layer" => "owner_grants"} = denial()
    refute_received {:planned, _}

    named = GovernedFixture.grant(%{"id" => "pi", "principals" => ["agent:pi"]})
    {:ok, :activated} = owner_grants(2, %{"grants" => [GovernedFixture.grant(), named]})
    assert %{"baseline_revision" => 1, "owner_grants_revision" => 2} = identity()
    assert ids.(new) == ["fixture.create", "fixture.inspect", "fixture.status"]

    {:ok, %{result: plan}} = Dispatcher.dry_run(new, "fixture.create", "1", @input)
    {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    assert {:ok, _} = Dispatcher.dispatch(new, "fixture.create", "1", @input, plan.approval_id)
    assert_received {:called, %{principal: "agent:pi"}, @input}

    # The same name behind another gateway is another caller.
    assert ids.(elsewhere) == ["fixture.status"]

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(elsewhere, "fixture.inspect", "1", @input)

    assert %{"policy_layer" => "baseline", "policy_reason" => "operation_not_granted"} = denial()
    refute_received {:called, _, _}
  end

  describe "a proposal" do
    test "outside the policy is refused with the document that excludes it" do
      baseline()
      key = %{key: "security.nesting", restricted: false}
      GovernedFixture.resolve_with(&{:ok, %{&1 | config: [key]}})
      assert {:error, %{code: :unavailable}} = propose()

      assert %{"policy_reason" => "not_granted", "policy_layer" => "baseline"} =
               refused = denial()

      assert %{"baseline_revision" => 1} = refused["policy"]
      refute inspect(refused) =~ "nesting"
      assert Repo.aggregate(Approval, :count) == 0
    end

    test "shows the approver the resolved plan, and only one the policy names can decide" do
      baseline()
      {:ok, %{result: plan}} = propose()

      assert %{plan_digest: "sha256:" <> _, namespace: "agents", profiles: ["default"]} =
               plan.plan

      deputy = %{@owner | principal: "deputy"}
      altered = put_in(plan.plan.limits["cpu"], 1)
      assert {:error, :approval_required} = Approvals.decide(deputy, plan, :approve)
      assert {:error, :approval_required} = Approvals.decide(@owner, altered, :approve)

      for broken <- [Map.delete(plan, :plan), %{plan | plan: nil}, %{plan | plan: %{}}],
          do: assert({:error, :approval_required} = Approvals.decide(@owner, broken, :approve))

      # The approver loses the right to decide with the policy that gave it.
      {:ok, :activated} = owner_grants(2, %{"approvers" => []})
      assert {:error, :approval_required} = Approvals.decide(@owner, plan, :approve)
      {:ok, :activated} = owner_grants(3)
      assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)

      # So does an approval already given.
      {:ok, :activated} = owner_grants(4, %{"approvers" => []})
      assert {:error, %{code: :approval_required}} = create(plan.approval_id)
      assert %{"policy_reason" => "approval_not_valid"} = denial()
    end

    test "can be approved only while the policy grants it, and denied at any time" do
      baseline()
      {:ok, %{result: plan}} = propose()
      {:ok, %{result: unwanted}} = propose()
      {:ok, :activated} = withdraw()
      assert {:error, :approval_required} = Approvals.decide(@owner, plan, :approve)
      assert entries("approval_decided") == []
      assert {:ok, :deny} = Approvals.decide(@owner, unwanted, :deny)
      assert [%{"policy" => %{"owner_grants_revision" => 2}}] = entries("approval_decided")

      # The first request is still open and counts again with the grant.
      {:ok, :activated} = owner_grants(3)
      assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
      assert {:ok, _} = create(plan.approval_id)
    end

    test "of a local call is hidden from the approver's journal, since no gateway decides it" do
      baseline()
      {:ok, _} = propose()
      entry = Repo.get_by!(Entry, kind: "approval_requested")
      signed = &Map.merge(&1, %{api_version: "1", generation: nil})
      {:ok, approver} = Visibility.new(signed.(@owner))
      refute Visibility.entry?(approver, entry)
      {:ok, operator} = Visibility.new(signed.(%{@owner | scopes: ["journal.read"]}))
      assert Visibility.entry?(operator, entry)
    end

    test "needs a complete plan from the provider in time" do
      baseline()
      dispatch_limits(%{timeout_ms: 50})

      for answer <- [
            fn _ -> {:error, :unavailable} end,
            fn _ -> raise "private detail" end,
            fn _ -> Process.sleep(:infinity) end,
            fn plan -> {:ok, Map.delete(plan, :limits)} end,
            fn plan -> {:ok, %{plan | config: [%{}]}} end,
            fn plan -> {:ok, %{plan | config: [%{key: "a", restricted: false} | :tail]}} end,
            fn plan -> {:ok, %{plan | devices: [%{type: "disk", restricted: false}]}} end,
            fn plan -> {:ok, %{plan | devices: nil}} end,
            fn plan -> {:ok, %{plan | image: %{remote: "images"}}} end,
            fn plan -> {:ok, %{plan | image: "images"}} end,
            fn plan -> {:ok, %{plan | profiles: "default"}} end,
            fn plan -> {:ok, %{plan | networks: [nil]}} end,
            fn plan -> {:ok, %{plan | namespace: 1}} end,
            # Not the one in the input, which the contract declares.
            fn plan -> {:ok, %{plan | namespace: "builds"}} end,
            fn plan -> {:ok, %{plan | namespace: nil}} end,
            fn plan -> {:ok, %{plan | limits: []}} end,
            fn plan -> {:ok, %{plan | limits: %{"cpu" => "2"}}} end,
            fn plan -> {:ok, Map.put(plan, :principal, "owner")} end,
            fn plan -> {:ok, %{plan | plan_digest: nil}} end,
            fn plan -> {:ok, %{plan | plan_digest: "sha256:short"}} end,
            fn plan -> {:ok, %{plan | limits: %{"cpu" => 0.5}}} end
          ] do
        GovernedFixture.resolve_with(answer)
        assert {:error, %{code: :unavailable}} = propose()
        assert %{"policy_reason" => "plan_unavailable"} = denial()
        assert {:error, %{code: :unavailable}} = inspect_one()
      end

      refute_received {:called, _, _}
    end
  end

  test "a stalled plan stops even if its caller disappears" do
    baseline()
    dispatch_limits(%{timeout_ms: 2_000, per_principal: 1})
    test = self()

    GovernedFixture.resolve_with(fn _ ->
      send(test, {:stalled, self()})
      Process.sleep(:infinity)
    end)

    # The first caller waits for the answer, the second is gone before it.
    {:ok, waiting} = Task.start(fn -> send(test, propose()) end)
    assert_receive {:stalled, _}, 5_000
    # Meanwhile it holds the caller's only slot.
    assert {:error, %{code: :limit_exceeded}} = propose()
    assert_receive {:error, %{code: :unavailable}}, 10_000
    until(fn -> not Process.alive?(waiting) end)

    {:ok, caller} = Task.start(fn -> propose() end)
    assert_receive {:stalled, worker}, 5_000
    monitor = Process.monitor(worker)
    gone = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^gone, :process, ^caller, _}, 5_000
    # The plan still runs, so it still holds the slot.
    assert Process.alive?(worker)
    assert {:error, %{code: :limit_exceeded}} = propose()
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 10_000
    until(fn -> :sys.get_state(Budget) == %{} end)
    GovernedFixture.resolve_with(&{:ok, &1})
    assert {:ok, _} = create(approved())
    assert :sys.get_state(Budget) == %{}
  end

  test "a finished plan gives the slot back to its caller, and nothing keeps it after both" do
    test = self()
    {:ok, limits} = Budget.limits()

    {:ok, caller} =
      Task.start(fn ->
        Budget.reserve(@agent, fn lease, ^limits ->
          Task.await(Task.async(fn -> :ok = Budget.hold(lease) end))
          send(test, :planned)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :planned
    pending? = &match?([{"agent:claude", ^caller, :pending}], Map.values(&1))
    until(fn -> pending?.(:sys.get_state(Budget)) end)
    Process.exit(caller, :kill)
    until(fn -> :sys.get_state(Budget) == %{} end)
  end

  test "a governed read that the policy wants approved is refused" do
    baseline()
    always = GovernedFixture.grant(%{"approval" => "always"})
    {:ok, :activated} = owner_grants(2, %{"grants" => [always]})
    assert {:error, %{code: :approval_required}} = inspect_one()
    refute_received {:called, _, _}
    assert %{"policy_reason" => "approval_required", "policy" => %{}} = denial()
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end
