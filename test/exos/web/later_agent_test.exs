defmodule ExOS.Web.LaterAgentTest do
  @moduledoc """
  An agent that the owner connects while ExOS runs. The baseline lists no agent, only the
  prefix of their names. Reads go to a script on a real Unix socket, and writes to
  `ExOS.GovernedFixture`.
  """
  use ExOS.ConnCase

  import Ecto.Query, only: [from: 2]
  import Phoenix.ChannelTest, only: [assert_push: 3, join: 3, refute_push: 3, socket: 3]
  import ExUnit.CaptureLog

  alias ExOS.{Admission, Assertion, Dispatcher, Executions, GovernedFixture, Providers, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Audit, Governance, Registry}
  alias ExOS.Crypto.Seal
  alias ExOS.Executions.{Execution, Pending}
  alias ExOS.Gateway.{Keys, Seed}
  alias ExOS.Journal.{Content, Routed}
  alias ExOS.Policy.Store
  alias ExOS.{PolicyFixtures, ProviderFixture, SealReader}
  alias ExOS.Web.GatewaySocket

  @agent "agent:never-seen-before"
  @reads ["incus_instance_get", "incus_instance_list"]
  @scopes ~w(executions.mutate executions.read executions.submit incus.read incus.write)
  @follow ["/executions", "/activity?after=0", "/journal"]
  @result %{"items" => []}
  @owner %{"principal" => "owner", "scopes" => ["approvals.decide"]}

  setup do
    {public, key} = keypair()
    :ok = Keys.put(two_gateways(public))
    start_supervised!({GovernedFixture, self()})
    :ok = Registry.register(GovernedFixture.Write)
    keys = [Dispatcher, Executions, Approvals, Audit, Governance]
    previous = for k <- keys, do: {k, Application.fetch_env(:exos, k)}

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Pending.Supervisor),
          do: DynamicSupervisor.terminate_child(Pending.Supervisor, pid)

      Registry.withdraw("fixture.create")
      Keys.put({:error, :no_seed})

      Enum.each(previous, fn
        {k, {:ok, value}} -> Application.put_env(:exos, k, value)
        {k, :error} -> Application.delete_env(:exos, k)
      end)
    end)

    # Only the policy names the approver, who is `owner` in both documents.
    for k <- [Dispatcher, Executions, Approvals, Audit], do: Application.delete_env(:exos, k)
    GovernedFixture.allow_writes(["agents"])
    provider()

    start_supervised!({Store, mode: :baseline, issuer: "macus", target: host_id()})
    open = for grant <- granted("ignored"), do: open(grant)
    fields = %{"owners" => ["owner"], "grants" => open}
    {:ok, :activated} = Store.activate(GovernedFixture.document("baseline", fields))
    {:ok, key: key}
  end

  # The same key signs for both, so only the name of the gateway tells them apart.
  defp two_gateways(public) do
    {reader, _} = reader()
    gateways = for name <- ["macus", "opsmaru"], do: {name, [{"k1", public, %{}}]}
    {:ok, seed} = Seed.parse(seed_document(gateways, %{"reader" => SealReader.document(reader)}))
    seed
  end

  defp provider do
    root = ProviderFixture.directory()
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 63}

    schema = %{
      "type" => "object",
      "properties" => %{"project" => text, "name" => text},
      "additionalProperties" => false
    }

    read =
      Map.merge(ProviderFixture.read(), %{
        "x-tama-scopes" => ["incus.read"],
        "description" => "Read an instance.",
        "x-exos-namespace" => "project",
        "requestBody" => %{
          "required" => true,
          "content" => %{"application/json" => %{"schema" => schema}}
        }
      })

    options = [entry: %{"target" => host_id()}, operations: for(id <- @reads, do: {id, read})]
    entry = ProviderFixture.enable(root, "exos-incus", options)

    ProviderFixture.serve(entry["socket"], fn
      %{request_path: "/provider/manifest"} ->
        manifest = entry["manifest"] |> File.read!() |> Jason.decode!()
        live = %{"target" => host_id(), "generation" => "7", "guard" => "guard"}
        {200, Map.merge(manifest, live)}

      %{request_path: "/provider/reads"} ->
        {200, %{"result" => @result}}
    end)

    :ok = Supervisor.terminate_child(ExOS.Supervisor, Providers)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Providers) end)
    start_supervised!({Providers, directory: ProviderFixture.enabled(root), interval: 20})
    until(fn -> Providers.status() == %{"exos-incus" => :active} end)
  end

  defp until(fun, attempts \\ 250) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(20) && until(fun, attempts - 1)
    end
  end

  # One grant for the reads, which have no limits, and one for the write.
  defp granted(name) do
    names = %{"principals" => [name]}
    reads = %{"id" => "reads", "operations" => @reads, "limits" => %{}}

    [
      PolicyFixtures.grant(Map.merge(names, reads)),
      GovernedFixture.grant(Map.merge(names, %{"id" => "writes"}))
    ]
  end

  defp open(grant) do
    new = [%{"gateway" => "macus", "prefix" => "agent:"}]
    Map.merge(grant, %{"principals" => [], "new_principals" => new})
  end

  # The owner connects or withdraws agents at the gateway, which sends the new document.
  defp name(key, grants) do
    revision = System.unique_integer([:positive, :monotonic]) + 1
    fields = %{"revision" => revision, "grants" => grants}
    bytes = GovernedFixture.document("owner_grants", fields)
    claims = %{"principal" => "owner", "scopes" => ["policy.read", "policy.write"]}
    assert json_response(signed(key, "PUT", "/policy/owner-grants", bytes, claims), 200)
  end

  defp signed(key, method, path, bytes, claims) do
    headers = if bytes == "", do: [], else: [{"content-type", "application/json"}]
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    request =
      %{
        "host" => "macus.internal",
        "method" => method,
        "path" => path,
        "principal" => @agent,
        "scopes" => @scopes,
        "api_version" => "1",
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      }
      |> Map.merge(claims)
      |> claims()
      |> signed_request(key, headers)

    {:ok, admitted} = Admission.admit(request)

    conn =
      build_conn()
      |> Map.put(:host, "macus.internal")
      |> put_req_header("exos-assertion", request.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    conn = Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)

    case method do
      "GET" -> get(conn, path)
      "PUT" -> put(conn, path, bytes)
      "POST" -> post(conn, path, bytes)
    end
  end

  defp look(key, path, claims \\ %{}), do: signed(key, "GET", path, "", claims)
  defp seen(key, path, claims \\ %{}), do: json_response(look(key, path, claims), 200)

  # What each of the three routes lists.
  defp follow(key, claims \\ %{}) do
    for path <- @follow do
      conn = look(key, path, claims)
      body = Jason.decode!(conn.resp_body)
      {conn.status, body["executions"] || body["events"] || body["entries"]}
    end
  end

  defp listed(key),
    do: Enum.sort(for o <- seen(key, "/catalog")["operations"], do: o["operation_id"])

  defp found(key, query) do
    bytes = Jason.encode!(%{"nonce" => nonce(), "query" => query, "limit" => 10})

    %{"results" => results} =
      json_response(signed(key, "POST", "/catalog/search", bytes, %{}), 200)

    Enum.sort(for r <- results, do: r["operation_id"])
  end

  defp submit(key, operation, input, claims \\ %{}) do
    step = %{
      "step_id" => "step",
      "operation_id" => operation,
      "contract_version" => "1",
      "input" => input
    }

    body = %{"dispatch_id" => assertion_id(), "nonce" => nonce(), "steps" => [step]}
    signed(key, "POST", "/executions", Jason.encode!(body), claims)
  end

  defp create(key, name) do
    receipt = json_response(submit(key, "fixture.create", input(name)), 202)
    assert receipt["stage"] == "awaiting_approval"
    receipt["execution_id"]
  end

  defp input(name), do: %{"project" => "agents", "name" => name}

  defp decide(key, id, choice, claims \\ %{}) do
    plan = Repo.get!(Approval, id).plan_sha256
    body = Jason.encode!(%{"step_id" => "step", "plan_sha256" => plan, "decision" => choice})
    claims = Map.merge(@owner, claims)
    conn = signed(key, "POST", "/executions/#{id}/approvals", body, claims)
    answer = Jason.decode!(conn.resp_body)
    {conn.status, answer["decision"] || answer["error"]["code"]}
  end

  defp ended(id) do
    with [{pid, _}] <- Elixir.Registry.lookup(Pending.Names, id) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end

    Repo.get!(Execution, id).current_state
  end

  defp subscribe(key, topic, claims \\ %{}) do
    headers = [{"upgrade", "websocket"}]
    uri = "/socket/websocket?vsn=2.0.0"
    # The same caller opens the socket and joins.
    who = Map.take(claims, ["gateway", "principal"])
    common = Map.merge(%{"host" => "macus.internal", "principal" => @agent}, who)
    sum = Headers.sha256(headers)
    upgrade = claims(Map.merge(common, %{"path" => uri, "headers_sha256" => sum}))
    {:ok, admitted} = Admission.admit(signed_request(upgrade, key, headers))

    joining = %{
      "method" => "JOIN",
      "path" => "/#{topic}?after=0",
      "api_version" => "1",
      "scopes" => ["executions.read"]
    }

    signed = common |> Map.merge(joining) |> Map.merge(claims) |> claims() |> Assertion.sign(key)
    socket = socket(GatewaySocket, nil, %{upgrade: admitted.assertion})
    join(socket, topic, %{"assertion" => signed, "after" => 0})
  end

  # The configuration, the seed with its generation, and the processes of the host.
  defp host do
    children = Supervisor.which_children(ExOS.Supervisor)

    %{
      configuration: Application.get_all_env(:exos),
      seed: Keys.current(),
      installation: Repo.all(from i in "policy_installations", select: i.id),
      processes: Enum.sort(for {id, pid, _, _} <- children, do: {inspect(id), pid})
    }
  end

  test "a new agent finds, reads, submits and follows, and the host stays as it was", %{key: key} do
    before = host()
    refute inspect(before, limit: :infinity) =~ @agent
    assert listed(key) == []
    assert submit(key, "incus_instance_list", %{}).status == 403
    assert submit(key, "fixture.create", input("web")).status == 403
    for {status, _} <- follow(key), do: assert(status == 403)

    name(key, granted(@agent))
    operations = ["fixture.create" | @reads]
    assert listed(key) == operations
    assert found(key, "instance") == operations

    # It can follow before it has anything.
    assert follow(key) == [{200, []}, {200, []}, {200, []}]
    assert {:ok, _, _} = subscribe(key, "activity:" <> host_id())

    read = json_response(submit(key, "incus_instance_list", %{"project" => "agents"}), 202)
    assert %{"stage" => "succeeded", "result" => @result, "execution_id" => reading} = read
    assert_push "execution", %{execution_id: ^reading, stage: "succeeded"}, 2_000

    id = create(key, "a-name-of-its-choice")
    assert_push "execution", %{execution_id: ^id, stage: "awaiting_approval"}, 2_000
    assert %{"stage" => "awaiting_approval"} = seen(key, "/executions/" <> id)
    refute_received {:called, _, _}
    assert decide(key, id, "approve") == {200, "approve"}
    assert ended(id) == "succeeded"
    assert_push "execution", %{execution_id: ^id, stage: "succeeded"}, 2_000
    assert_received {:called, _, %{"name" => "a-name-of-its-choice"}}
    refute_received {:called, _, _}
    assert %{"stage" => "succeeded"} = seen(key, "/executions/" <> id)

    assert host() == before
  end

  test "an agent that lost its grant keeps its past and starts nothing", %{key: key} do
    name(key, granted(@agent))
    finished = create(key, "one")
    assert decide(key, finished, "approve") == {200, "approve"}
    assert ended(finished) == "succeeded"
    assert_received {:called, _, _}
    Application.put_env(:exos, :approval_ttl_ms, 1_500)
    on_exit(fn -> Application.delete_env(:exos, :approval_ttl_ms) end)
    waiting = create(key, "two")
    assert {:ok, _, _} = subscribe(key, "activity:" <> host_id())

    name(key, [])
    assert listed(key) == [] and found(key, "instance") == []

    for {operation, input} <- [
          {"incus_instance_list", %{"project" => "agents"}},
          {"fixture.create", input("three")}
        ],
        do: assert(json_response(submit(key, operation, input), 403))

    assert ended(waiting) == "not_submitted"
    refute_received {:called, _, _}
    assert_push "execution", %{execution_id: ^waiting, stage: "not_submitted"}, 2_000
    past(key, finished, "succeeded")
    past(key, waiting, "not_submitted")
  end

  test "nobody can approve a write of an agent that lost its grant", %{key: key} do
    name(key, granted(@agent))
    [id, denied] = for name <- ["one", "two"], do: create(key, name)
    assert {:ok, _, _} = subscribe(key, "activity:" <> host_id())
    name(key, [])

    # The approver has no content grant, and still sees and opens both requests.
    %{"approvals" => asked} = seen(key, "/executions", @owner)
    assert Enum.sort(for a <- asked, do: a["execution_id"]) == Enum.sort([id, denied])
    previews = for a <- asked, do: "/journal/#{a["sequence"]}/content"
    for path <- previews, do: assert(seen(key, path, @owner)["sealed"])

    # The agent reads that its writes wait, not what the approver is shown.
    past(key, id, "awaiting_approval")
    for path <- previews, do: assert(look(key, path).status == 404)

    # Nobody else ends the write by trying.
    for who <- [@agent, "agent:other"],
        do: assert(decide(key, id, "approve", %{"principal" => who}) == {403, "approval_refused"})

    past(key, id, "awaiting_approval")

    assert decide(key, id, "approve") == {409, "plan_not_allowed"}
    assert ended(id) == "not_submitted"
    assert_push "execution", %{execution_id: ^id, stage: "not_submitted"}, 2_000
    assert decide(key, denied, "deny") == {200, "deny"}
    assert ended(denied) == "not_submitted"

    assert seen(key, "/executions/" <> id)["reason"] == "not_permitted"
    assert seen(key, "/executions/" <> denied)["reason"] == "approval_denied"
    for id <- [id, denied], do: past(key, id, "not_submitted")
    assert seen(key, "/executions", @owner)["approvals"] == []
    for path <- previews, do: assert(look(key, path, @owner).status == 404)

    # Also not after the agent gets its grant back.
    name(key, granted(@agent))
    assert decide(key, id, "approve") == {409, "approval_closed"}
    past(key, id, "not_submitted")
    assert %Approval{decision_sequence: nil} = Repo.get!(Approval, id)
    refute_received {:called, _, _}
  end

  # The agent reads its execution through every route, while the gateway signs for it.
  defp past(key, id, stage) do
    shown = seen(key, "/executions/" <> id)
    assert shown["stage"] == stage
    assert shown in seen(key, "/executions")["executions"]
    events = all(key, "/executions/#{id}/events", "events")
    assert List.last(events)["payload"]["stage"] == stage
    assert events -- all(key, "/activity", "events") == []
    entries = all(key, "/journal", "entries")

    assert %{"sequence" => request} =
             Enum.find(entries, &(&1["kind"] == "request" and id == execution(&1)))

    assert seen(key, "/journal/#{request}/content")["sealed"]
    unsigned = %{"scopes" => @scopes -- ["executions.read"]}

    for path <- ["/executions/#{id}", "/journal/#{request}/content" | @follow],
        do: assert(look(key, path, unsigned).status in [403, 404])
  end

  # Every page, as a gateway reads them. One covers a limited part of the journal.
  defp all(key, path, field, cursor \\ 0) do
    page = seen(key, "#{path}?after=#{cursor}")
    if page["more"], do: page[field] ++ all(key, path, field, page["after"]), else: page[field]
  end

  defp execution(entry), do: entry["metadata"]["execution_id"]

  test "nobody else can tell that the execution exists", %{key: key} do
    other = "agent:other"

    name(
      key,
      granted(@agent) ++ Enum.map(granted(other), &Map.update!(&1, "id", fn i -> i <> "-2" end))
    )

    id = create(key, "one")
    unknown = ExOS.UUIDv7.generate()

    # The prefix counts only behind the gateway `macus`, so the other one gets less.
    for {claims, status} <- [
          {%{"principal" => other}, 404},
          {%{"gateway" => "opsmaru"}, 403},
          {%{"principal" => "agent:unnamed"}, 403}
        ],
        path <- ["", "/events?after=0"] do
      [asked, never] =
        for id <- [id, unknown], do: look(key, "/executions/" <> id <> path, claims)

      assert {asked.status, asked.resp_body} == {never.status, never.resp_body}
      assert asked.status == status
    end

    assert follow(key, %{"principal" => other}) == [{200, []}, {200, []}, {200, []}]
    sequence = Repo.get!(Execution, id).journal_sequence
    assert look(key, "/journal/#{sequence}/content", %{"principal" => other}).status == 404

    claims = %{"principal" => other}
    [asked, never] = for id <- [id, unknown], do: subscribe(key, "executions:" <> id, claims)
    assert {:error, %{"error" => %{"code" => "unknown_route"}}} = asked
    assert asked == never
    assert {:ok, _, _} = subscribe(key, "activity:" <> host_id(), claims)
    refute_push "execution", _, 600
  end

  # What the router admits for an agent, and what the provider reports about it.
  defp routed(key, principal) do
    [plain, upgraded] =
      for _ <- 1..2 do
        claims = %{"method" => "POST", "path" => "/v1.51/containers/create"}
        host = %{"host" => "docker.macus.internal", "principal" => principal}
        {:ok, admitted} = Admission.admit(signed_request(claims(Map.merge(claims, host)), key))
        admitted.journal_sequence
      end

    provider = %{id: "exos-containers-gateway", label: "docker"}
    bodies = %{"request" => sealed("asked"), "response" => sealed("answered")}
    outcome = %{"type" => "outcome", "sequence" => plain, "status" => 201, "ended_at" => 1}
    stream = %{"type" => "stream", "sequence" => upgraded, "at" => 1}
    opened = Map.merge(stream, %{"event" => "opened", "kind" => "terminal"})
    typed = Map.merge(stream, %{"event" => "content", "number" => 1, "part" => sealed("typed")})
    unknown = %{outcome | "sequence" => 1_000_000 + plain}
    assert {:ok, :recorded} = Routed.record(provider, Map.merge(outcome, bodies))
    assert {:ok, :recorded} = Routed.record(provider, opened)
    assert {:ok, :recorded} = Routed.record(provider, typed)
    assert {:ok, :gap} = Routed.record(provider, unknown)
  end

  defp sealed(text) do
    {reader, _} = reader()
    id = ExOS.UUIDv7.generate()
    {:ok, sealed} = Seal.seal(reader, Content.context(host_id(), id), text)
    {:ok, %{reader: %{key_id: key_id}}} = Keys.current()
    content = %{"id" => id, "key_id" => key_id, "sealed" => sealed}
    %{"length" => byte_size(text), "content" => content}
  end

  test "routed requests stay with the operator, also those of the agent itself", %{key: key} do
    other = "agent:other"
    name(key, granted(@agent))
    assert {:ok, _, _} = subscribe(key, "activity:" <> host_id())
    for principal <- [@agent, other], do: routed(key, principal)

    journal = ["journal.content.read", "journal.read"]
    Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => journal})
    operator = %{"principal" => "owner", "scopes" => journal}
    kinds = ~w(request routed_outcome routed_request routed_stream)
    routed = Enum.filter(seen(key, "/journal", operator)["entries"], &(&1["kind"] in kinds))
    ours = Enum.filter(routed, &(&1["principal"] in [@agent, other]))

    for principal <- [@agent, other] do
      found = for e <- ours, e["principal"] == principal, uniq: true, do: e["kind"]
      assert Enum.sort(found) == kinds
    end

    # Not even with the scopes, which grant nothing without the host's configuration.
    for scopes <- [@scopes, Enum.sort(journal ++ @scopes)] do
      claims = %{"scopes" => scopes}
      assert follow(key, claims) == [{200, []}, {200, []}, {200, []}]
      never = look(key, "/journal/999999/content", claims)
      assert never.status == 404

      for %{"kind" => kind, "sequence" => sequence} <- ours do
        path = "/journal/#{sequence}/content"

        if kind in ["request", "routed_outcome"],
          do: assert(seen(key, path, operator)["sealed"])

        asked = look(key, path, claims)
        assert {asked.status, asked.resp_body} == {never.status, never.resp_body}
      end
    end

    refute_push "execution", _, 600
    refute_push "approval", _, 0
  end

  describe "a caller without any execution" do
    test "follows only while the policy names it, with the scope", %{key: key} do
      name(key, granted(@agent))
      assert follow(key) == [{200, []}, {200, []}, {200, []}]
      unsigned = %{"scopes" => @scopes -- ["executions.read"]}
      for {status, _} <- follow(key, unsigned), do: assert(status == 403)

      assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
               subscribe(key, "activity:" <> host_id(), unsigned)

      assert {:ok, _, joined} = subscribe(key, "activity:" <> host_id())
      monitor = Process.monitor(joined.channel_pid)
      Process.unlink(joined.channel_pid)
      name(key, granted("agent:other"))
      assert_receive {:DOWN, ^monitor, :process, _, :normal}, 2_000
      for {status, _} <- follow(key), do: assert(status == 403)

      assert {:error, %{"error" => %{"code" => "unknown_route"}}} =
               subscribe(key, "activity:" <> host_id())
    end

    test "is not named by two documents that grant it different operations", %{key: key} do
      [reads, writes] = granted(@agent)
      # Nothing in common, so there is no operation that it could run.
      revision = System.unique_integer([:positive, :monotonic]) + 1
      name(key, [reads])
      fields = %{"revision" => revision, "owners" => ["owner"], "grants" => [open(writes)]}
      {:ok, _} = Store.activate(GovernedFixture.document("baseline", fields))
      for {status, _} <- follow(key), do: assert(status == 403)
    end

    test "gets nothing while the policy is stopped, and an old one keeps its past", %{key: key} do
      name(
        key,
        granted(@agent) ++
          Enum.map(granted("agent:new"), &Map.update!(&1, "id", fn i -> i <> "-2" end))
      )

      %{"execution_id" => id} =
        json_response(submit(key, "incus_instance_list", %{"project" => "agents"}), 202)

      stop_supervised!(Store)
      new = %{"principal" => "agent:new"}
      for {status, _} <- follow(key, new), do: assert(status == 403)
      assert [{200, [%{"execution_id" => ^id}]}, {200, [_ | _]}, {200, [_ | _]}] = follow(key)
      assert %{"stage" => "succeeded"} = seen(key, "/executions/" <> id)
      assert listed(key) == []
      assert submit(key, "incus_instance_list", %{"project" => "agents"}).status == 403
    end

    test "is told to try again while the policy cannot be read", %{key: key} do
      name(key, granted(@agent))
      Repo.query!("ALTER TABLE policy_installations RENAME TO away")

      for path <- @follow do
        assert %{"code" => "journal_unavailable", "retryable" => true} =
                 json_response(look(key, path), 503)["error"]
      end

      Repo.query!("ALTER TABLE away RENAME TO policy_installations")
      assert follow(key) == [{200, []}, {200, []}, {200, []}]

      # A seed that gets damaged after the admission hides the host of the policy.
      {:ok, seed} = Keys.current()
      stop_supervised!(Store)
      start_supervised!({Store, mode: :baseline, issuer: "macus"})
      caller = %{gateway: "macus", principal: @agent, target: host_id()}
      approver = %{caller | principal: "owner"} |> Map.put(:scopes, ["approvals.decide"])
      assert Governance.named?(caller)
      assert Governance.approver(approver)

      capture_log(fn ->
        Keys.put({:error, :invalid})
        :sys.get_state(Store)
        assert_raise ExOS.Policy.UnavailableError, fn -> Governance.named?(caller) end
        assert_raise ExOS.Policy.UnavailableError, fn -> Governance.approver(approver) end
      end)

      Keys.put(seed)
      :sys.get_state(Store)
      assert Governance.named?(caller)
    end
  end
end
