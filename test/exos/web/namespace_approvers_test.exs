defmodule ExOS.Web.NamespaceApproversTest do
  @moduledoc """
  Which approver a governed write belongs to, by the target and the namespace of its journal
  entries. The tests write these entries themselves, so no provider or waiting process has
  to know anything about them.
  """
  use ExOS.GovernedWriteCase

  alias ExOS.Capability.{Approval, Approvals, Governance}
  alias ExOS.Executions.Execution
  alias ExOS.{GovernedFixture, Journal, Repo, UUIDv7}
  alias ExOS.Journal.{Content, Entry, Replay}
  alias ExOS.Policy.Store

  @elsewhere "exos-vz-2"
  @operation "fixture.create"
  @scopes ["approvals.decide"]
  @people ~w(builder deputy owner)

  # Both documents of the policy name the same approvers, as {who, target, namespaces}.
  defp approvers(names, operations \\ [@operation]) do
    list =
      for {who, target, namespaces} <- names do
        %{
          "principals" => [who],
          "targets" => [target],
          "operations" => operations,
          "namespaces" => namespaces
        }
      end

    targets = [host_id(), @elsewhere]
    grant = GovernedFixture.grant(%{"namespaces" => ["builds", "web"], "targets" => targets})
    fields = %{"grants" => [grant], "approvers" => list}
    revision = System.unique_integer([:positive, :monotonic]) + 10
    baseline = GovernedFixture.document("baseline", Map.put(fields, "revision", revision))
    {:ok, :activated} = Store.activate(baseline)
    grants(fields)
  end

  # A write of `agent:claude` that waits for its decision, as the journal has it. `more` gives
  # its request further metadata, from its ID.
  defp asked(namespace, target \\ host_id(), more \\ fn _ -> %{} end) do
    id = UUIDv7.generate()
    now = now()
    digest = String.duplicate("a", 64)
    route = %{"method" => "POST", "route" => "context:executions"}
    route = Map.merge(route, %{"body" => %{"sha256" => digest}, "namespace_unknown" => true})
    admission = append({nil, target}, "routed_request", route)
    step = %{"execution_id" => id, "step_id" => "create"}
    step = Map.merge(step, %{"operation_id" => @operation, "contract_version" => "1"})

    receipt = %{
      "admission_sequence" => admission.sequence,
      "dispatch_id" => id,
      "request_sha256" => digest,
      "deadline" => now + 300_000,
      "governed" => "write"
    }

    append({namespace, target}, "execution_recorded", Map.merge(step, receipt))

    request = %{
      "approval_id" => id,
      "correlation_id" => id,
      "plan_sha256" => digest,
      "issued_at" => now,
      "expires_at" => now + 300_000
    }

    request = step |> Map.merge(request) |> Map.merge(installation()) |> Map.merge(more.(id))
    {:ok, preview} = Content.seal("the preview of #{id}")
    append({namespace, target}, "approval_requested", request, content: preview)
    rebuild()
    id
  end

  # What a start of ExOS writes about a write that waited, or a denial about its write.
  defp ended(id, "restarted" = reason) do
    %{request_sequence: sequence, expires_at: expiry} = Repo.get!(Approval, id)
    closed = %{"operation_id" => @operation, "expires_at" => expiry}
    follow(id, "approval_expired", Map.put(closed, "request_sequence", sequence))
    finish(id, reason)
    rebuild()
  end

  defp ended(id, "approval_denied" = reason) do
    %{request_sequence: sequence, plan_sha256: plan} = Repo.get!(Approval, id)
    decision = %{"decision" => "deny", "request_sequence" => sequence, "plan_sha256" => plan}
    decision = Map.merge(decision, %{"operation_id" => @operation, "contract_version" => "1"})
    follow(id, "approval_decided", Map.merge(decision, installation()), principal: "owner")
    finish(id, reason)
    rebuild()
  end

  defp finish(id, reason) do
    ids = %{"execution_id" => id, "step_id" => "create"}
    deadline = Repo.get!(Execution, id).deadline
    metadata = Map.merge(ids, %{"deadline" => deadline, "reason" => reason})
    append(place(id), "execution_not_submitted", metadata)
  end

  defp follow(id, kind, metadata, more \\ []) do
    ids = %{"approval_id" => id, "correlation_id" => id}
    append(place(id), kind, Map.merge(ids, metadata), more)
  end

  defp place(id) do
    entry = request(id)
    {entry.namespace, entry.target}
  end

  defp append({namespace, target}, kind, metadata, more \\ []) do
    attrs = %{kind: kind, gateway: "macus", principal: "agent:claude", metadata: metadata}
    attrs = Map.merge(attrs, %{namespace: namespace, target: target})
    {:ok, entry} = attrs |> Map.merge(Map.new(more)) |> Journal.append(now: now())
    entry
  end

  defp installation, do: approver("owner", host_id()).installation

  defp approver(who, target) do
    Governance.approver(%{gateway: "macus", principal: who, target: target, scopes: @scopes})
  end

  defp request(id), do: Repo.get!(Entry, Repo.get!(Approval, id).request_sequence)
  defp rebuild, do: {:ok, _} = Replay.rebuild()

  defp as(who, target), do: %{"principal" => who, "target" => target, "scopes" => @scopes}

  # The feed, the snapshot and the journal show the same requests.
  defp seen(key, who, target \\ host_id()) do
    get = &json_response(signed(key, "GET", &1, nil, as(who, target)), 200)
    events = pages(key, "/activity", as(who, target))
    feed = for %{"event" => "approval", "payload" => p} <- events, do: p["execution_id"]
    assert length(feed) == length(events)
    assert %{"approvals" => approvals, "executions" => []} = get.("/executions")
    assert Enum.map(approvals, & &1["execution_id"]) == feed
    entries = pages(key, "/journal", as(who, target))
    assert Enum.map(entries, & &1["metadata"]["execution_id"]) == feed
    feed
  end

  defp preview(key, id, who, target \\ host_id()) do
    path = "/journal/#{request(id).sequence}/content"
    signed(key, "GET", path, nil, as(who, target)).status
  end

  # The plan is compared only after the approver, so this asks who may decide and changes nothing.
  defp may_decide?(key, id, who, target \\ host_id()) do
    wrong = decision(id, "approve", %{"plan_sha256" => String.duplicate("0", 64)})

    case decide(key, id, wrong, as(who, target)) do
      {409, "plan_mismatch"} -> true
      {403, "approval_refused"} -> false
    end
  end

  # One of each, or none of them.
  defp decides?(key, id, who, target \\ host_id()) do
    answers = [
      id in seen(key, who, target),
      preview(key, id, who, target) == 200,
      may_decide?(key, id, who, target)
    ]

    assert [answer] = Enum.uniq(answers)
    answer
  end

  describe "two namespaces on one target" do
    test "each approver sees, opens and decides the requests of their own", %{key: key} do
      approvers([{"owner", host_id(), ["web"]}, {"builder", host_id(), ["builds"]}])
      [web, builds] = [asked("web"), asked("builds")]

      assert seen(key, "owner") == [web]
      assert seen(key, "builder") == [builds]

      for {id, who, expected} <- [
            {web, "owner", true},
            {web, "builder", false},
            {builds, "owner", false},
            {builds, "builder", true}
          ],
          do: assert(decides?(key, id, who) == expected)
    end

    test "an approver of both gets both, and of none sees nothing", %{key: key} do
      approvers([{"owner", host_id(), ["builds", "web"]}, {"deputy", host_id(), ["other"]}])
      ids = [asked("web"), asked("builds")]
      assert seen(key, "owner") == ids
      for id <- ids, do: assert(decides?(key, id, "owner"))
      assert seen(key, "deputy") == []
      for id <- ids, do: refute(decides?(key, id, "deputy"))
    end

    test "only the whole name counts, and an entry without one is nobody's" do
      approvers([{"owner", host_id(), ["web"]}])
      entry = request(asked("web"))
      owner = approver("owner", host_id())
      assert Governance.decides?(owner, entry)

      for name <- ["Web", "we", "web2", "web.", "", nil],
          do: refute(Governance.decides?(owner, %{entry | namespace: name}))
    end

    test "an approver of another operation there decides nothing", %{key: key} do
      approvers([{"owner", host_id(), ["web"]}], ["fixture.inspect"])
      refute decides?(key, asked("web"), "owner")
    end
  end

  describe "the same name on two targets" do
    test "is two namespaces, each with its own approver", %{key: key} do
      approvers([{"owner", host_id(), ["web"]}, {"deputy", @elsewhere, ["web"]}])
      [here, there] = [asked("web"), asked("web", @elsewhere)]

      assert seen(key, "owner") == [here]
      assert seen(key, "deputy", @elsewhere) == [there]
      assert decides?(key, here, "owner")
      assert decides?(key, there, "deputy", @elsewhere)

      # The name alone is never enough, whatever else a route checks.
      for {id, who, target} <- [{here, "deputy", @elsewhere}, {there, "owner", host_id()}],
          do: refute(Governance.decides?(approver(who, target), request(id)))

      # Whoever signs for the other target gets nothing there either.
      for {id, who} <- [{here, "deputy"}, {there, "owner"}, {there, "deputy"}],
          do: refute(may_decide?(key, id, who))

      for {id, who} <- [{there, "owner"}, {here, "owner"}, {here, "deputy"}],
          do: refute(may_decide?(key, id, who, @elsewhere))
    end

    test "a target and a namespace from different entries never combine", %{key: key} do
      approvers([{"owner", host_id(), ["web"]}, {"owner", @elsewhere, ["builds"]}])
      [builds, web] = [asked("builds"), asked("web", @elsewhere)]
      assert seen(key, "owner") == []
      assert seen(key, "owner", @elsewhere) == []
      refute decides?(key, builds, "owner")
      refute decides?(key, web, "owner", @elsewhere)
    end
  end

  test "a recorded request has its namespace and no digest of it", %{key: key} do
    id = submitted(key, %{"project" => "agents", "name" => "private-name"})
    assert request(id).namespace == "agents"
    assert [%{"approval_id" => ^id} = metadata] = entries("approval_requested")
    refute is_map_key(metadata, "resources_sha256")
    refute inspect(metadata) =~ "agents"
    assert decides?(key, id, "owner")
  end

  test "matching needs nothing that a restart loses", %{key: key} do
    approvers([{"owner", host_id(), ["web"]}, {"builder", host_id(), ["builds"]}])
    # The digest of the other namespace is there and valid. Only the field counts.
    digest = &Approvals.resources_digest(&1, %{"namespace" => "builds"})
    web = asked("web", host_id(), &%{"resources_sha256" => digest.(&1)})

    for _ <- 1..2 do
      assert decides?(key, web, "owner")
      refute decides?(key, web, "builder")
      Approvals.create_plan_key()
    end
  end

  describe "a write that has ended" do
    setup do
      approvers([
        {"owner", host_id(), ["web"]},
        {"deputy", host_id(), ["web"]},
        {"builder", host_id(), ["builds"]},
        {"builder", @elsewhere, ["web"]}
      ])

      :ok
    end

    test "with a restart is closed for its approver and refused for others", %{key: key} do
      [web, builds] = ids = [asked("web"), asked("builds")]
      for id <- ids, do: ended(id, "restarted")

      answers = fn ->
        for id <- ids, who <- @people, choice <- ["approve", "deny"], into: MapSet.new() do
          {id, who, decide(key, id, decision(id, choice), as(who, host_id()))}
        end
      end

      closed = {409, "approval_closed"}
      refused = {403, "approval_refused"}

      expected =
        MapSet.new([
          {web, "owner", closed},
          {web, "deputy", closed},
          {web, "builder", refused},
          {builds, "owner", refused},
          {builds, "deputy", refused},
          {builds, "builder", closed}
        ])

      assert answers.() == expected
      # The policy also comes back from what is stored.
      stop_supervised!(Store)
      start_supervised!({Store, mode: :baseline, issuer: "macus", target: host_id()})
      restart()
      assert answers.() == expected

      # Nobody can still see or open it, and none of the answers was recorded as a decision.
      for who <- @people, do: assert(seen(key, who) == [])
      for id <- ids, who <- @people, do: refute(preview(key, id, who) == 200)
      assert entries("approval_decided") == []
    end

    test "on another target is closed only for the approver there", %{key: key} do
      [here, there] = ids = [asked("web"), asked("web", @elsewhere)]
      for id <- ids, do: ended(id, "restarted")
      restart()

      for {id, who, target, expected} <- [
            {here, "owner", host_id(), {409, "approval_closed"}},
            {there, "builder", @elsewhere, {409, "approval_closed"}},
            {here, "builder", host_id(), {403, "approval_refused"}},
            {here, "builder", @elsewhere, {403, "approval_refused"}},
            {there, "builder", host_id(), {403, "approval_refused"}},
            {there, "owner", host_id(), {403, "approval_refused"}},
            {there, "owner", @elsewhere, {403, "approval_refused"}}
          ],
          do: assert(decide(key, id, decision(id, "approve"), as(who, target)) == expected)
    end

    test "with a decision tells it to its approvers only, also after a restart", %{key: key} do
      web = asked("web")
      ended(web, "approval_denied")

      check = fn ->
        # The one who decided gets the same answer again, and it stays the first one.
        assert decide(key, web, decision(web, "deny")) == {:ok, "deny"}

        for {who, choice} <- [{"owner", "approve"}, {"deputy", "approve"}, {"deputy", "deny"}] do
          conn = post_decision(key, web, decision(web, choice), as(who, host_id()))
          assert %{"code" => "already_decided", "decision" => "deny"} = error(conn, 409)
        end

        conn = post_decision(key, web, decision(web, "deny"), as("builder", host_id()))
        error = error(conn, 403)
        assert error["code"] == "approval_refused"
        refute is_map_key(error, "decision")
      end

      check.()
      restart()
      check.()
      assert length(entries("approval_decided")) == 1
    end

    defp error(conn, status), do: json_response(conn, status)["error"]
  end
end
