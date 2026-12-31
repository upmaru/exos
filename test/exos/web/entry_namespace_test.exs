defmodule ExOS.Web.EntryNamespaceTest do
  @moduledoc """
  Which namespace each journal entry has, from the signed request to the end of an execution.
  The provider is a script with a create and a read.
  """
  use ExOS.ProviderWriteCase

  import ExOS.JournalFixtures, only: [cut!: 4, drop_contents: 0, expire_claims: 0]
  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias ExOS.{Admission, Dispatcher, Executions, Journal, PolicyFixtures, ProviderFixture, Repo}
  alias ExOS.Capability.{Budget, Governance, Namespace}
  alias ExOS.Executions.{Execution, Submitted}
  alias ExOS.Journal.{Entry, Replay}
  alias ExOS.Policy.Store

  @create "incus_instance_create"
  @get "incus_instance_get"
  @agents %{"project" => "agents", "name" => "web"}
  @unknown {nil, true}

  setup do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 255}
    input = ProviderFixture.input(%{"project" => text, "name" => text}, ["name"], "project")
    create = Map.put(input, "x-tama-scopes", ["incus.write"])
    read = Map.merge(ProviderFixture.read(), create)
    provider = scripted(operations: [{@create, create}, {@get, read}])
    allow_host(["agents", "builds"])
    allow([to("agents")])
    {:ok, provider: provider}
  end

  # A create and a read of one project, for `agent:claude` if nothing else is said.
  defp to(project, principal \\ "agent:claude"), do: {project, principal}

  defp allow(pairs) do
    grants =
      for {{project, principal}, n} <- Enum.with_index(pairs) do
        create =
          PolicyFixtures.grant(%{
            "id" => "create-#{n}",
            "principals" => [principal],
            "operations" => [@create],
            "namespaces" => [project],
            "image_remotes" => ["local"]
          })

        # A read never fits a grant with limits.
        [create, %{create | "id" => "read-#{n}", "operations" => [@get], "limits" => %{}}]
      end

    grant(%{}, %{"grants" => List.flatten(grants)})
  end

  # Check while the test still owns the shared connection. ExUnit stops the supervised
  # processes before on_exit, which can interrupt a query and release the connection.
  defp assert_no_project_metadata do
    for entry <- Repo.all(Entry), field <- ~w(project projects namespace) do
      refute is_map_key(Journal.metadata(entry), field), "#{entry.kind} has #{field}"
    end
  end

  defp step(operation, input), do: body(input, %{"operation_id" => operation})
  defp all, do: Repo.all(from e in Entry, order_by: e.sequence)
  defp last_sequence, do: Repo.aggregate(Entry, :max, :sequence)

  defp says(entry), do: {entry.namespace, Journal.metadata(entry)["namespace_unknown"]}

  # Every entry about the execution, with its namespace.
  defp trail(id) do
    for entry <- all(),
        metadata = Journal.metadata(entry),
        id in [metadata["execution_id"], metadata["approval_id"], metadata["correlation_id"]],
        do: {entry.kind, says(entry)}
  end

  defp in_agents(kinds), do: for(kind <- kinds, do: {kind, {"agents", nil}})

  defp waits(key, input \\ @agents) do
    receipt = json_response(submit(key, step(@create, input)), 202)
    assert %{"stage" => "awaiting_approval", "execution_id" => id} = receipt
    id
  end

  # The entries that one request leaves, without the one of its admission.
  defp left(fun) do
    before = last_sequence() || 0
    result = fun.()
    [admission | entries] = Enum.filter(all(), &(&1.sequence > before))
    assert admission.kind == "routed_request"
    {result, admission, for(e <- entries, do: {e.kind, says(e)})}
  end

  @started ~w(request execution_recorded approval_requested approval_decided capability_intent capability_accepted)

  describe "a governed write has the namespace of its input in every entry" do
    test "from its request to its end", %{key: key, provider: provider} do
      {id, admission, _} = left(fn -> waits(key) end)
      # Nobody has read the body yet.
      assert says(admission) == @unknown
      approve(key, id)
      reaches(id, "running", native())
      progress(provider, id, completed())
      reaches(id, "succeeded")
      assert trail(id) == in_agents(@started ++ ["capability_outcome"])
      assert Repo.get!(Execution, id).namespace == "agents"
      assert {:ok, _} = Replay.verify()
      assert_no_project_metadata()
    end

    test "with a restart after its admission", %{key: key, provider: provider} do
      id = waits(key)
      approve(key, id)
      reaches(id, "running", native())
      stop_follower()
      # The policy closes the project meanwhile, which changes nothing about the past.
      allow([to("builds")])
      restart()
      progress(provider, id, completed())
      start_follower(provider.root)
      reaches(id, "succeeded")
      assert trail(id) == in_agents(@started ++ ["capability_outcome"])
      assert_no_project_metadata()
    end

    test "with a receipt that corrects it later", %{key: key, provider: provider} do
      stop_follower()
      id = waits(key)
      approve(key, id)
      reaches(id, "running", native())
      [intent] = Submitted.intents(Submitted.open())
      late = %{intent | recorded_at: System.os_time(:millisecond) - :timer.hours(30)}
      assert Submitted.record(late, :unknown, 0) == :ended
      progress(provider, id, completed())
      restart()
      start_follower(provider.root, late_interval: 20)
      reaches(id, "succeeded")
      assert trail(id) == in_agents(@started ++ ["capability_outcome", "capability_reconciled"])
      assert_no_project_metadata()
    end

    test "that ends before it starts", %{key: key} do
      first = ~w(request execution_recorded approval_requested)

      denied = waits(key)
      assert decide(key, denied, decision(denied, "deny")) == {:ok, "deny"}
      ends = ~w(approval_decided execution_not_submitted)
      assert trail(denied) == in_agents(first ++ ends)

      lost = waits(key)
      restart()
      assert ended(lost) == "not_submitted"
      assert [_, _, _ | rest] = trail(lost)
      assert {"execution_not_submitted", {"agents", nil}} in rest
      assert Enum.all?(rest, &match?({_, {"agents", nil}}, &1))

      expire_after(20_000)
      late = waits(key)
      journal_expired(late)
      assert decide(key, late, decision(late, "approve")) == {409, "approval_closed"}
      ends = ~w(approval_expired execution_not_submitted)
      assert trail(late) == in_agents(first ++ ends)
      assert_no_project_metadata()
    end

    test "also in what refuses it after it was recorded", %{key: key} do
      id = waits(key)
      approver = %{"principal" => "agent:pi"}

      {_, admission, entries} =
        left(fn -> decide(key, id, decision(id, "approve"), approver) end)

      assert says(admission) == @unknown
      assert [{"refusal", {"agents", nil}}] = Enum.filter(entries, &(elem(&1, 0) == "refusal"))
      assert Enum.all?(entries, &(elem(&1, 1) == {"agents", nil}))

      # Nobody can say what a decision about no execution is about.
      none = ExOS.UUIDv7.generate()
      {_, _, entries} = left(fn -> post_decision(key, none, decision(id, "approve")) end)
      assert entries != [] and Enum.all?(entries, &(elem(&1, 1) == @unknown))

      held(fn -> approve(key, id) end, fn -> allow([to("builds")]) end)
      assert ended(id) == "not_submitted"
      assert {"capability_denied", {"agents", nil}} in trail(id)
      assert_no_project_metadata()
    end
  end

  describe "a read" do
    @read ~w(request execution_recorded capability_intent capability_outcome)

    test "has the namespace that it names, or the one that ExOS chose", %{key: key} do
      for input <- [@agents, %{"name" => "web"}] do
        receipt = json_response(submit(key, step(@get, input)), 202)
        assert %{"stage" => "succeeded", "execution_id" => id} = receipt
        assert_received {:read, %{"input" => @agents}}
        assert trail(id) == in_agents(@read)
        assert Repo.get!(Execution, id).namespace == "agents"
      end

      assert_no_project_metadata()
    end

    test "that ends in a denial keeps it, also if nobody has it any more", %{key: key} do
      submit = fn -> Task.async(fn -> submit(key, step(@get, @agents)) end) end
      read = held(submit, fn -> allow([to("builds")]) end)
      assert %{"execution_id" => id} = json_response(Task.await(read, 15_000), 404)
      kinds = ~w(request execution_recorded capability_denied)
      assert trail(id) == in_agents(kinds)
      assert_no_project_metadata()
    end
  end

  describe "a refusal" do
    @long String.duplicate("a", 254)

    test "has the namespace only if the policy opens it to somebody", %{key: key} do
      allow([to("agents"), to("builds", "agent:pi")])

      cases = [
        {"builds", {"builds", nil}},
        {"hidden-project", @unknown},
        {@long, @unknown},
        {"-hidden/project", @unknown}
      ]

      log =
        capture_log([level: :debug], fn ->
          for operation <- [@create, @get], {project, expected} <- cases do
            input = %{@agents | "project" => project}
            {conn, _, entries} = left(fn -> submit(key, step(operation, input)) end)
            assert conn.status in [400, 403]
            assert entries == [{"request", expected}, {"refusal", expected}]
          end
        end)

      stored = inspect(all(), limit: :infinity, printable_limit: :infinity)
      for name <- ["hidden", @long], text <- [log, stored], do: refute(text =~ name)
      assert Repo.aggregate(Execution, :count) == 0
      assert_no_project_metadata()
    end

    test "does not know the one of a request that ExOS cannot read", %{key: key} do
      for body <- [
            step("incus_instance_other", @agents),
            step("fixture.other", @agents),
            %{"steps" => []},
            step(@create, %{"name" => "web"}),
            step(@create, %{@agents | "project" => 1})
          ] do
        {conn, _, entries} = left(fn -> submit(key, body) end)
        assert conn.status in [400, 403]
        assert {"refusal", @unknown} == List.keyfind(entries, "refusal", 0)
        assert Enum.all?(entries, &(elem(&1, 1) == @unknown))
      end

      assert_no_project_metadata()
    end

    test "of a body that nobody could decode does not know it either", %{key: key} do
      admitted = admitted(key, step(@create, @agents))
      before = last_sequence()
      :ok = Admission.refused(admitted, :invalid_body)
      entries = for e <- all(), e.sequence > before, do: {e.kind, says(e)}
      assert entries == [{"refusal", @unknown}]
      assert_no_project_metadata()
    end

    test "names nothing while no policy is in force", %{key: key} do
      stop_supervised!(Store)

      for operation <- [@create, @get] do
        {conn, _, entries} = left(fn -> submit(key, step(operation, @agents)) end)
        assert conn.status >= 400
        assert {"refusal", @unknown} in entries
        assert Enum.all?(entries, &(elem(&1, 1) == @unknown))
      end

      assert_no_project_metadata()
    end

    test "about an execution counts only on its own target", %{key: key} do
      id = waits(key)
      assert Namespace.recorded(host_id(), id) == {:ok, "agents"}
      assert Namespace.recorded("exos-vz-2", id) == :error

      for id <- ["none", nil, 1, ExOS.UUIDv7.generate()],
          do: assert(Namespace.recorded(host_id(), id) == :error)

      assert Namespace.recorded(nil, id) == :error
      assert_no_project_metadata()
    end

    test "takes nothing from a receipt that the journal does not confirm", %{key: key} do
      allow([to("agents"), to("builds")])
      id = waits(key)
      malformed = [%{}, %{"decision" => "approve"}, decision(id, "perhaps")]
      stored = Repo.get!(Execution, id)

      refusals = fn ->
        for body <- malformed do
          {conn, _, entries} = left(fn -> post_decision(key, id, body) end)
          assert json_response(conn, 400)["error"]["code"] == "invalid_decision"
          [says] = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
          says
        end
        |> Enum.uniq()
      end

      assert refusals.() == [{"agents", nil}]

      for change <- [
            [namespace: "builds"],
            [namespace: nil],
            [target: "exos-vz-2"],
            [step_id: "other"]
          ] do
        drift(id, change)

        for target <- [host_id(), "exos-vz-2"],
            do: assert(Namespace.recorded(target, id) == {:ok, :unknown})

        assert refusals.() == [@unknown]
        drift(id, Map.to_list(Map.take(stored, Keyword.keys(change))))
        assert refusals.() == [{"agents", nil}]
      end

      # The entries are there, and the receipt is gone.
      Repo.delete!(stored)
      assert Namespace.recorded(host_id(), id) == {:ok, :unknown}
      assert refusals.() == [@unknown]
      assert_no_project_metadata()
    end

    test "of a write whose receipt drifted while it waited names no other project", ctx do
      %{key: key} = ctx
      allow([to("agents"), to("builds")])
      id = waits(key)

      held(fn -> approve(key, id) end, fn ->
        allow([to("builds")])
        drift(id, namespace: "builds")
      end)

      until(fn -> waiting() == [] end)
      assert {"capability_denied", @unknown} in trail(id)
      # Only the deliberate policy changes name builds, never the drifted receipt.
      builds =
        for entry <- all(),
            entry.namespace == "builds",
            do: {entry.kind, Journal.metadata(entry)["event"]}

      assert builds == [
               {"policy", "namespace_opened"},
               {"policy", "namespace_closed"},
               {"policy", "namespace_opened"},
               {"policy", "namespace_access"}
             ]

      assert_no_project_metadata()
    end

    defp drift(id, change),
      do: {1, _} = Repo.update_all(from(x in Execution, where: x.id == ^id), set: change)

    test "leaves no budget behind that waits for a failed test" do
      running? = fn -> match?({:status, _, _, [_, :running | _]}, :sys.get_status(Budget)) end
      assert_raise RuntimeError, fn -> held(fn -> raise "start" end, fn -> :ok end) end
      assert running?.()
      assert_no_project_metadata()
    end

    test "of a call that was never recorded follows the same rule" do
      caller = %{gateway: "macus", principal: "agent:claude", target: host_id()}
      # No caller chooses the field, whatever the host passes on.
      caller = Map.merge(caller, %{scopes: ["incus.write"], namespace: "builds"})

      for {project, expected} <- [{"agents", {"agents", nil}}, {"hidden", @unknown}] do
        input = %{@agents | "project" => project}
        assert {:error, %{correlation_id: id}} = Dispatcher.dispatch(caller, @create, "1", input)
        assert trail(id) == [{"capability_denied", expected}]
      end

      assert_no_project_metadata()
    end
  end

  test "neither a header nor another part of the body changes the field", %{key: key} do
    allow([to("agents"), to("builds")])
    headers = for name <- ~w(exos-namespace x-exos-namespace namespace), do: {name, "builds"}
    agent = %{"principal" => "agent:claude", "scopes" => submit_scopes()}
    conn = signed(key, "POST", "/executions", step(@get, @agents), agent, headers)
    assert %{"stage" => "succeeded", "execution_id" => id} = json_response(conn, 202)
    assert trail(id) == in_agents(@read)

    [first] = step(@get, @agents)["steps"]

    for body <- [
          Map.put(step(@get, @agents), "namespace", "builds"),
          %{step(@get, @agents) | "steps" => [Map.put(first, "namespace", "builds")]}
        ] do
      {conn, _, entries} = left(fn -> submit(key, body) end)
      assert conn.status == 400
      assert Enum.all?(entries, &(elem(&1, 1) == @unknown))
    end

    assert_no_project_metadata()
  end

  test "replay restores the namespace from the start and after a cut", %{key: key} do
    allow([to("agents"), to("builds")])

    read = fn project ->
      input = %{@agents | "project" => project}
      json_response(submit(key, step(@get, input)), 202)["execution_id"]
    end

    first = read.("agents")
    through = last_sequence()
    second = read.("builds")
    # One that waits is rebuilt as well.
    third = waits(key)
    all = %{first => "agents", second => "builds", third => "agents"}
    now = fn -> Map.new(Repo.all(Execution), &{&1.id, &1.namespace}) end
    assert now.() == all

    rebuilt = fn ->
      Repo.delete_all(Execution)
      assert {:ok, _} = Replay.rebuild()
      now.()
    end

    assert rebuilt.() == all
    assert_no_project_metadata()
    # As retention does before a cut.
    drop_contents()
    expire_claims()
    cut!(host_id(), keypair(), key, through)
    assert rebuilt.() == Map.delete(all, first)
    assert_no_project_metadata()
  end

  test "what is about no namespace says neither a name nor that it is unknown", %{key: key} do
    caller = %{"principal" => "owner", "scopes" => ["executions.read", "journal.read"]}
    host = {"macus", "owner", host_id()}
    Application.put_env(:exos, Executions, %{host => %{read_own: true}})

    for path <- ["/executions", "/activity?after=0", "/catalog/none"] do
      signed(key, "GET", path, nil, caller)
    end

    assert Enum.any?(all(), &(&1.kind == "policy"))

    for entry <- all() do
      if entry.kind == "policy" and
           Journal.metadata(entry)["event"] in ~w(namespace_opened namespace_closed namespace_access) do
        assert is_binary(entry.namespace)
      else
        assert says(entry) == {nil, nil}
      end
    end

    # The host opens the project for writes, and that alone gives no entry one.
    assert Application.fetch_env!(:exos, Governance) != %{}
    assert_no_project_metadata()
  end
end
