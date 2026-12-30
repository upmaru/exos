defmodule ExOS.Web.GovernedReadTest do
  @moduledoc """
  Reads of a provider through the signed gateway routes, from the search to the finished
  execution. The provider is a script on a real Unix socket.

  After every test the whole database, the feed, the events of each execution and the logs
  are searched for the instance's name, a value of the result, the nonces of the
  submissions and a digest of the result without a nonce.
  """
  use ExOS.ConnCase

  import Ecto.Query, only: [from: 2]
  import ExOS.JournalFixtures, only: [unwritable: 1]

  alias ExOS.{Admission, Dispatcher, Executions, Journal, Providers, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Audit, Budget}
  alias ExOS.Executions.{Events, Execution}
  alias ExOS.Gateway.Keys
  alias ExOS.GatewayReadFixture
  alias ExOS.Journal.{Content, Entry, Replay, Retention}
  alias ExOS.Policy.Store
  alias ExOS.PolicyFixtures
  alias ExOS.ProviderFixture

  @name "marked-instance"
  @value "marked-value"
  @nonce "marked-nonce"
  @agent "agent:claude"
  @scopes ["executions.read", "executions.submit", "incus.read"]
  @reads ["incus_instance_get", "incus_instance_list", "incus_instance_state_get"]
  @get %{"project" => "agents", "name" => @name}

  # Incus can report a counter without a limit, and another provider a fraction.
  @result %{"item" => %{"name" => @name, "note" => @value}, "usage" => [2 ** 63, 0.25]}

  setup do
    {public, key} = keypair()
    :ok = Keys.put(seed(public))
    {:ok, logs} = Agent.start(fn -> [] end)
    level = Logger.level()
    Logger.configure(level: :debug)
    :ok = :logger.add_handler(:marked, __MODULE__, %{config: %{logs: logs}})

    modules = [Executions, Dispatcher, Audit, Retention]
    saved = for module <- modules, do: {module, Application.fetch_env(:exos, module)}
    for module <- [Executions, Dispatcher], do: Application.delete_env(:exos, module)
    Application.put_env(:exos, Audit, %{{"macus", "operator", host_id()} => ["journal.read"]})

    # Exit callbacks run in reverse, so the check below still has its configuration.
    on_exit(fn ->
      Keys.put({:error, :no_seed})

      for {module, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:exos, module, value)
          :error -> Application.delete_env(:exos, module)
        end
      end
    end)

    on_exit(fn ->
      :logger.remove_handler(:marked)
      Logger.configure(level: level)
      nothing_leaked(logs)
    end)

    {:ok, Map.put(provider(), :key, key)}
  end

  # The handler of this test's log lines.
  def log(event, %{config: %{logs: logs}}) do
    line = event |> :logger_formatter.format(%{}) |> to_string()
    Agent.cast(logs, &[line | &1])
  end

  defp nothing_leaked(logs) do
    operator = %{gateway: "macus", principal: "operator", target: host_id(), generation: nil}
    operator = Map.merge(operator, %{scopes: ["journal.read"], api_version: "1"})
    topics = for id <- Repo.all(from x in Execution, select: x.id), do: "executions:" <> id

    events = for topic <- ["activity:" <> host_id() | topics], do: events(operator, topic, 0)

    %{rows: tables} = Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'")
    rows = for [table] <- tables, do: Repo.query!(~s(SELECT * FROM "#{table}")).rows
    cells = for cell <- List.flatten(rows), is_binary(cell), do: [cell, 0]
    stored = IO.iodata_to_binary(cells)
    assert stored =~ host_id()
    lines = Agent.get(logs, & &1)
    seen = inspect({events, lines}, limit: :infinity, printable_limit: :infinity)

    for mark <- [@name, @value, @nonce | plain_digests()],
        text <- [stored, seen],
        do: refute(:binary.match(text, mark) != :nomatch, "found #{inspect(mark)}")
  end

  # Of the result as it was sent and with its keys in order, in the usual notations.
  defp plain_digests do
    %{"item" => %{"name" => name, "note" => note}, "usage" => usage} = @result

    ordered =
      ~s({"item":{"name":"#{name}","note":"#{note}"},"usage":#{Jason.encode!(usage)}})

    for json <- Enum.uniq([ordered, Jason.encode!(@result)]),
        digest = :crypto.hash(:sha256, json),
        text <-
          [digest, Base.encode16(digest), Base.encode16(digest, case: :lower)] ++
            [Base.encode64(digest, padding: false), Base.url_encode64(digest, padding: false)],
        do: text
  end

  defp events(reader, topic, cursor) do
    {:ok, page} = Events.page(reader, topic, cursor)
    page.events ++ if(page.more, do: events(reader, topic, page.after), else: [])
  end

  # The provider

  # Takes the place of the application's own registry, which has no providers here.
  defp provider do
    root = ProviderFixture.directory()
    test = self()
    {:ok, script} = start_supervised({Agent, fn -> fn _ -> {200, %{"result" => @result}} end end})
    options = [entry: %{"target" => host_id()}, operations: operations()]
    entry = ProviderFixture.enable(root, "exos-incus", options)

    server =
      ProviderFixture.serve(entry["socket"], fn
        %{request_path: "/provider/manifest"} ->
          manifest = entry["manifest"] |> File.read!() |> Jason.decode!()
          live = %{"target" => host_id(), "generation" => "7", "guard" => "guard"}
          {200, Map.merge(manifest, live)}

        %{method: "POST", request_path: "/provider/reads"} = conn ->
          {:ok, body, _} = read_body(conn)
          send(test, {:asked, Jason.decode!(body)})
          Agent.get(script, & &1).(conn)
      end)

    :ok = Supervisor.terminate_child(ExOS.Supervisor, Providers)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Providers) end)
    start_supervised!({Providers, directory: ProviderFixture.enabled(root), interval: 20})
    until(fn -> Providers.status() == %{"exos-incus" => :active} end)
    %{root: root, script: script, entry: entry, server: server}
  end

  defp operations do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 63}
    project = %{"project" => text}
    named = Map.put(project, "name", text)

    [
      {"incus_instance_list", read(Map.put(project, "limit", %{"type" => "integer"}), [])},
      {"incus_instance_get", read(named, ["name"])},
      {"incus_instance_state_get", read(named, ["name"])},
      {"incus_instance_create", Map.put(input(named, []), "x-tama-scopes", ["incus.write"])}
    ]
  end

  defp read(properties, required) do
    ProviderFixture.read()
    |> Map.merge(input(properties, required))
    |> Map.merge(%{"x-tama-scopes" => ["incus.read"], "description" => "Read an instance."})
  end

  defp input(properties, required) do
    schema = %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }

    content = %{"application/json" => %{"schema" => schema}}

    %{
      "requestBody" => %{"required" => true, "content" => content},
      "x-exos-namespace" => "project"
    }
  end

  # Without a directory a check does nothing, also one that is already scheduled. One that is
  # running would still notice a change, so this waits for a moment without any. Returns the
  # directory.
  defp pause_checks do
    directory = :sys.get_state(Providers).directory

    until(fn ->
      :sys.replace_state(Providers, fn state ->
        if Enum.all?(state.providers, fn {_, one} -> one.check == nil end),
          do: %{state | directory: nil},
          else: state
      end).directory == nil
    end)

    directory
  end

  defp answer(%{script: script}, fun), do: Agent.update(script, fn _ -> fun end)

  defp until(fun, attempts \\ 250) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(20) && until(fun, attempts - 1)
    end
  end

  # The policy

  # Without limits, because a grant with limits never covers a read.
  defp grant(overrides \\ %{}) do
    PolicyFixtures.grant(Map.merge(%{"operations" => @reads, "limits" => %{}}, overrides))
  end

  defp policy(grants, revision \\ 1) do
    if revision == 1,
      do: start_supervised!({Store, mode: :standalone, issuer: "operator", target: host_id()})

    grants = Enum.with_index(grants, &Map.put(&1, "id", "grant-#{&2}"))
    document = PolicyFixtures.fields("standalone", %{"grants" => grants, "revision" => revision})
    {:ok, :activated} = document |> Jason.encode!() |> Store.activate()
    :ok
  end

  # The gateway

  defp request(key, method, path, bytes, changes) do
    conn = delivery(key, method, path, bytes, changes)
    if method == "POST", do: post(conn, path, bytes), else: get(conn, path)
  end

  defp delivery(key, method, path, bytes, changes) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    signed =
      %{
        "host" => "macus.internal",
        "method" => method,
        "path" => path,
        "principal" => @agent,
        "api_version" => "1",
        "scopes" => @scopes,
        "headers_sha256" => Headers.sha256(headers),
        "body" => %{"length" => byte_size(bytes), "sha256" => digest}
      }
      |> Map.merge(changes)
      |> Map.update!("scopes", &Enum.sort/1)
      |> claims()
      |> signed_request(key, headers)

    {:ok, admitted} = Admission.admit(signed)

    conn =
      build_conn()
      |> Map.put(:host, "macus.internal")
      |> put_req_header("exos-assertion", signed.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
  end

  defp look(key, path, changes \\ %{}), do: request(key, "GET", path, "", changes)

  defp body(operation, input, overrides \\ %{}) do
    step = %{
      "step_id" => "read",
      "operation_id" => operation,
      "contract_version" => "1",
      "input" => input
    }

    %{"dispatch_id" => assertion_id(), "nonce" => @nonce <> nonce(), "steps" => [step]}
    |> Map.merge(overrides)
  end

  defp submit(key, body, changes \\ %{}),
    do: request(key, "POST", "/executions", Jason.encode!(body), changes)

  # Stops after the receipt is recorded and before the read gets a slot and its intent.
  defp submit_until_slot(key, body) do
    :ok = :sys.suspend(Budget)
    task = Task.async(fn -> submit(key, body) end)
    until(fn -> executions() == 1 end)
    task
  end

  defp search(key, query, changes \\ %{}) do
    bytes = Jason.encode!(%{"nonce" => @nonce <> nonce(), "query" => query, "limit" => 10})
    json_response(request(key, "POST", "/catalog/search", bytes, changes), 200)["results"]
  end

  defp found(key, query, changes \\ %{}),
    do: key |> search(query, changes) |> Enum.map(& &1["operation_id"]) |> Enum.sort()

  defp listed(key, changes \\ %{}) do
    %{"operations" => operations} = json_response(look(key, "/catalog", changes), 200)
    Enum.map(operations, & &1["operation_id"])
  end

  # The journal

  defp entries(kind) do
    for entry <- Repo.all(from e in Entry, where: e.kind == ^kind, order_by: e.sequence),
        do: {entry, Journal.metadata(entry)}
  end

  defp executions, do: Repo.aggregate(Execution, :count)

  # Refused before anything is recorded: the answer, and what the journal says about it.
  defp refused(conn, status) do
    %{"error" => error} = json_response(conn, status)
    {_, metadata} = List.last(entries("refusal"))
    assert metadata["code"] == error["code"]
    refute_received {:asked, _}
    {error, metadata}
  end

  test "an agent that no host entry names finds a read, runs it and gets the result", %{key: key} do
    policy([grant()])
    assert listed(key) == @reads
    assert found(key, "instance") == @reads

    body = body("incus_instance_get", @get)
    conn = submit(key, body)
    assert %{"stage" => "succeeded", "result" => @result} = json_response(conn, 202)
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    assert_received {:asked, asked}

    assert asked == %{
             "provider" => "exos-incus",
             "target" => host_id(),
             "generation" => "7",
             "operation_id" => "incus_instance_get",
             "contract_version" => "1",
             "input" => @get
           }

    refute_received {:asked, _}

    # The journal has the sealed request, the decision and the size and digest of the result.
    assert [{request, _}] = entries("request")
    assert request |> open_content() |> Jason.decode!() == body
    assert [{intent, decided}] = entries("capability_intent")
    assert %{"policy" => %{"revision" => 1} = policy} = decided
    refute is_map_key(decided, "project")
    assert intent.namespace == "agents"
    assert request.sequence < intent.sequence

    assert [{outcome, %{"code" => "ok", "policy" => ^policy} = ended}] =
             entries("capability_outcome")

    assert outcome.content_sha256 == nil
    assert intent.content_sha256 == nil

    # A reader who opens the request can check a copy of the result.
    bytes =
      ~s({"item":{"name":"#{@name}","note":"#{@value}"},"usage":[9223372036854775808,0.25]})

    digest = :crypto.hash(:sha256, ["exos-read-result/1", 0, body["nonce"], 0, bytes])

    assert ended["result"] == %{
             "length" => byte_size(bytes),
             "sha256" => Base.encode16(digest, case: :lower)
           }

    assert {:ok, _} = Replay.rebuild()
  end

  describe "discovery" do
    test "agrees with execution for one granted read of three", %{key: key} do
      policy([grant(%{"operations" => ["incus_instance_list"]})])
      assert listed(key) == ["incus_instance_list"]
      assert found(key, "incus_instance_list") == ["incus_instance_list"]
      assert json_response(submit(key, body("incus_instance_list", %{})), 202)["result"]
      assert_received {:asked, _}

      for id <- @reads -- ["incus_instance_list"] do
        assert found(key, id) == []
        assert {%{"code" => "execution_forbidden"}, _} = refused(submit(key, body(id, @get)), 403)
      end
    end

    test "returns the provider's whole contract in the fields of a core operation", context do
      %{key: key, entry: entry} = context
      policy([grant()])
      [hit | _] = search(key, "incus_instance_get")
      {:ok, _, contract} = Providers.resolve(host_id(), "incus_instance_get")

      assert %{
               "operation_id" => "incus_instance_get",
               "contract_version" => "1",
               "effects" => "read_only",
               "approval" => "none",
               "governed" => true,
               "permissions" => ["incus.read"],
               "resource_fields" => ["project"],
               "usage" => usage
             } = hit

      assert usage =~ "project_required"
      assert hit["input_schema"] == contract.input_schema
      assert hit["result_schema"] == contract.result_schema
      for private <- [entry["socket"], "exos-incus"], do: refute(Jason.encode!(hit) =~ private)

      fields = for {field, _} <- GatewayReadFixture.descriptor(), do: to_string(field)
      assert fields -- Map.keys(hit) == []
    end

    test "hides reads without the scope, the grant, the policy or the provider", context do
      %{key: key, root: root} = context
      assert listed(key) == []
      policy([grant()])

      for changes <- [%{"scopes" => ["executions.read"]}, %{"principal" => "agent:other"}] do
        assert listed(key, changes) == []
        assert found(key, "instance", changes) == []
      end

      assert listed(key) == @reads
      ProviderFixture.disable(root, "exos-incus")
      until(fn -> Providers.status() == %{} end)
      assert listed(key) == []
      assert found(key, "instance") == []
    end

    test "does not find a create without its host entry, whatever the policy says", %{key: key} do
      policy([grant(%{"operations" => ["incus_instance_create" | @reads]})])
      scopes = %{"scopes" => ["incus.write", "executions.mutate" | @scopes]}
      assert listed(key, scopes) == @reads
      assert found(key, "instance", scopes) == @reads
      create = body("incus_instance_create", @get)
      assert {%{"code" => "execution_forbidden"}, _} = refused(submit(key, create, scopes), 403)
      assert executions() == 0
    end

    test "shows core operations and reads in one ranking", %{key: key} do
      GatewayReadFixture.install()
      policy([grant(%{"principals" => ["owner"]})])
      owner = %{"principal" => "owner", "scopes" => ["fixture.read" | @scopes]}
      assert listed(key, owner) == ["fixture.read" | @reads]
      assert found(key, "read", owner) == ["fixture.read" | @reads]
      assert found(key, "fixture.read", owner) == ["fixture.read"]
      # The scope of a read is private to the index and grants nothing.
      assert found(key, "read") == []
    end
  end

  describe "without authority" do
    test "each missing scope or grant is the same refusal, and nothing is recorded", %{key: key} do
      policy([grant()])
      body = body("incus_instance_get", @get)

      missing =
        for scope <- @scopes, do: submit(key, body, %{"scopes" => List.delete(@scopes, scope)})

      others = [
        submit(key, body, %{"principal" => "agent:other"}),
        submit(key, body("incus_instance_get", %{@get | "project" => "staging"})),
        submit(key, body("incus_instance_missing", @get)),
        submit(key, put_in(body, ["steps", Access.at(0), "contract_version"], "2"))
      ]

      errors = for conn <- missing ++ others, do: json_response(conn, 403)

      assert Enum.uniq(errors) == [
               %{
                 "error" => %{
                   "code" => "execution_forbidden",
                   "message" => "execution access denied",
                   "retryable" => false
                 }
               }
             ]

      refute_received {:asked, _}
      assert executions() == 0
      assert length(entries("refusal")) == length(errors)
      # The owner can see what was asked for, sealed, and which policy refused it.
      reasons =
        for {_, m} <- entries("refusal"), do: {m["policy_reason"], m["policy"]["revision"]}

      assert {"operation_not_granted", 1} in reasons
      assert {"not_granted", 1} in reasons
      assert Repo.aggregate(Content, :count) == length(errors)
    end

    test "a project outside the policy is denied with the same words as an unknown one",
         context do
      %{key: key} = context
      policy([grant()])

      [first, second] =
        for project <- ["staging", "nowhere"] do
          input = %{@get | "project" => project}
          {error, metadata} = refused(submit(key, body("incus_instance_get", input)), 403)
          refute inspect(metadata) =~ project
          {error, Map.take(metadata, ["code", "policy", "policy_reason", "policy_layer"])}
        end

      assert first == second
      assert {_, %{"policy_reason" => "not_granted", "policy" => %{"revision" => 1}}} = first
    end

    test "a read that needs an approval is refused, and nobody is asked", %{key: key} do
      policy([grant(%{"approval" => "always"})])
      assert listed(key) == []
      {error, metadata} = refused(submit(key, body("incus_instance_list", %{})), 403)
      assert error["code"] == "execution_forbidden"
      assert metadata["policy_reason"] == "approval_required"
      assert Repo.aggregate(Approval, :count) == 0
      assert executions() == 0
    end

    test "a grant with limits does not cover a read", %{key: key} do
      policy([grant(%{"limits" => %{"cpu" => 4}})])
      assert listed(key) == []

      assert {%{"code" => "execution_forbidden"}, _} =
               refused(submit(key, body("incus_instance_list", %{})), 403)
    end

    test "a policy change between search and read counts", %{key: key} do
      policy([grant()])
      assert found(key, "instance") == @reads
      policy([], 2)
      {_, metadata} = refused(submit(key, body("incus_instance_get", @get)), 403)
      assert %{"policy" => %{"revision" => 2}} = metadata
      assert executions() == 0
    end

    test "a policy change after the receipt ends the execution as denied", %{key: key} do
      policy([grant()])
      task = submit_until_slot(key, body("incus_instance_get", @get))
      policy([], 2)
      :sys.resume(Budget)

      conn = Task.await(task)
      assert %{"stage" => "denied", "error" => error} = json_response(conn, 404)
      assert error["code"] == "unavailable"
      assert [{_, denied}] = entries("capability_denied")

      assert %{"policy" => %{"revision" => 2}, "policy_reason" => "operation_not_granted"} =
               denied

      assert denied["operation_id"] == "incus_instance_get"
      assert entries("capability_intent") == []
      refute_received {:asked, _}
    end

    test "an input that does not fit leaves no execution", %{key: key} do
      policy([grant()])

      for input <- [%{}, %{"name" => 1}, Map.put(@get, "other", @value), %{"name" => ""}] do
        {error, metadata} = refused(submit(key, body("incus_instance_get", input)), 400)

        assert error == %{
                 "code" => "invalid_input",
                 "message" => "the input does not fit the operation's contract",
                 "retryable" => false
               }

        refute is_map_key(metadata, "policy_reason")
      end

      assert executions() == 0
    end

    test "a large input that does not fit is not stored at all", %{key: key} do
      policy([grant()])
      input = Map.put(@get, "other", String.duplicate("x", 3_000_000))
      {error, _} = refused(submit(key, body("incus_instance_get", input)), 400)
      assert error["code"] == "invalid_input"
      assert Repo.aggregate(Content, :count) == 0
      assert executions() == 0
    end
  end

  describe "one project per read" do
    test "the only allowed one is used, recorded and sent", %{key: key} do
      policy([grant()])
      assert json_response(submit(key, body("incus_instance_list", %{})), 202)["result"]
      assert_received {:asked, %{"input" => %{"project" => "agents"}}}
      assert [{%{namespace: "agents"}, metadata}] = entries("capability_intent")
      refute is_map_key(metadata, "project")
    end

    test "several are named to the caller and not to the journal", %{key: key} do
      policy([
        grant(%{"namespaces" => ["staging", "agents"]}),
        grant(%{"namespaces" => ["foreign"], "principals" => ["agent:other"]}),
        grant(%{"namespaces" => ["other"], "operations" => ["incus_instance_get"]})
      ])

      {error, metadata} = refused(submit(key, body("incus_instance_list", %{})), 400)

      assert error == %{
               "code" => "project_required",
               "message" => "name one of the projects",
               "retryable" => false,
               "projects" => ["agents", "staging"],
               "more" => false
             }

      for project <- error["projects"], do: refute(inspect(metadata) =~ project)
      assert executions() == 0
    end

    test "at most 32 are named", %{key: key} do
      names = for n <- 10..42, do: "p#{n}"
      policy([grant(%{"namespaces" => Enum.reverse(names)})])
      {error, _} = refused(submit(key, body("incus_instance_list", %{})), 400)
      assert %{"projects" => projects, "more" => true} = error
      assert projects == Enum.take(names, 32)
    end
  end

  describe "the finished execution" do
    test "is readable for its caller alone, without a host entry", %{key: key} do
      policy([grant()])
      paths = ["/executions", "/activity?after=0", "/journal"]
      # The policy names the caller, who has nothing yet.
      for {path, list} <- Enum.zip(paths, ["executions", "events", "entries"]),
          do: assert(json_response(look(key, path), 200)[list] == [])

      body = body("incus_instance_get", @get)
      %{"execution_id" => id} = json_response(submit(key, body), 202)

      receipt = json_response(look(key, "/executions/" <> id), 200)
      assert %{"stage" => "succeeded", "steps" => [%{"step_id" => "read"}]} = receipt
      refute is_map_key(receipt, "result")

      events = json_response(look(key, "/executions/#{id}/events?after=0"), 200)["events"]
      assert Enum.map(events, & &1["payload"]["stage"]) == ["recorded", "running", "succeeded"]
      assert json_response(look(key, "/activity?after=0"), 200)["events"] == events

      assert %{"executions" => [%{"execution_id" => ^id}]} =
               json_response(look(key, "/executions"), 200)

      %{"entries" => entries} = json_response(look(key, "/journal"), 200)
      assert [%{"kind" => "request"} = request | _] = entries
      assert length(entries) == 4
      content = "/journal/#{request["sequence"]}/content"
      assert json_response(look(key, content), 200)["sealed"]

      # Without the policy the caller keeps its own history and starts nothing.
      policy([], 2)
      assert json_response(look(key, "/executions/" <> id), 200) == receipt

      for changes <- [%{"principal" => "agent:other"}, %{"scopes" => ["incus.read"]}],
          path <- ["/executions/" <> id, "/executions/#{id}/events?after=0", content | paths] do
        assert look(key, path, changes).status in [403, 404]
      end
    end

    test "does not open the caller's executions of core", %{key: key} do
      GatewayReadFixture.install()
      policy([grant(%{"principals" => ["owner"]})])
      owner = %{"principal" => "owner", "scopes" => ["fixture.read" | @scopes]}

      core =
        json_response(submit(key, body("fixture.read", GatewayReadFixture.input()), owner), 202)

      assert core["stage"] == "succeeded"
      Application.delete_env(:exos, Executions)

      # An execution of core opens nothing for a caller whom the policy does not name.
      policy([], 2)

      for path <- ["/executions", "/executions/" <> core["execution_id"], "/journal"],
          do: assert(look(key, path, owner).status == 403)

      policy([grant(%{"principals" => ["owner"]})], 3)
      assert look(key, "/executions/" <> core["execution_id"], owner).status == 404
      assert json_response(look(key, "/executions", owner), 200)["executions"] == []
      assert json_response(look(key, "/journal", owner), 200)["entries"] == []

      governed = json_response(submit(key, body("incus_instance_get", @get), owner), 202)
      page = json_response(look(key, "/executions", owner), 200)
      assert Enum.map(page["executions"], & &1["execution_id"]) == [governed["execution_id"]]

      path = "/executions/" <> core["execution_id"]
      for path <- [path, path <> "/events"], do: assert(look(key, path, owner).status == 404)

      ids =
        for e <- json_response(look(key, "/journal", owner), 200)["entries"],
            do: e["metadata"]["execution_id"]

      assert Enum.uniq(ids) == [governed["execution_id"]]
      [{request, _} | _] = entries("request")
      assert look(key, "/journal/#{request.sequence}/content", owner).status == 404
    end
  end

  test "a core read and a core write still need the host's entries", %{key: key} do
    GatewayReadFixture.install()
    policy([grant(%{"principals" => ["owner"]})])
    scopes = ["fixture.read", "executions.mutate" | @scopes]
    owner = %{"principal" => "owner", "scopes" => scopes}
    read = body("fixture.read", GatewayReadFixture.input())
    GatewayReadFixture.grant([])
    assert {%{"code" => "execution_forbidden"}, _} = refused(submit(key, read, owner), 403)
    write = body("fixture.remove", GatewayReadFixture.input())
    assert {%{"code" => "execution_forbidden"}, _} = refused(submit(key, write, owner), 403)

    GatewayReadFixture.grant([{"fixture.read", "1", GatewayReadFixture.input()}])
    Application.delete_env(:exos, Dispatcher)
    assert json_response(submit(key, read, owner), 404)["error"]["code"] == "unavailable"
    refute_received {:read, _, _}
  end

  describe "a repeated dispatch" do
    test "gives back the receipt and asks the provider only once", %{key: key} do
      policy([grant()])
      body = body("incus_instance_get", @get)
      %{"execution_id" => id} = json_response(submit(key, body), 202)
      assert_received {:asked, _}

      again = json_response(submit(key, body), 202)
      assert %{"execution_id" => ^id, "stage" => "succeeded"} = again
      refute is_map_key(again, "result")

      # Whatever the policy says now, the receipt exists.
      policy([], 2)
      assert %{"execution_id" => ^id} = json_response(submit(key, body), 202)

      # Without the scope it says only that something is recorded.
      hidden = submit(key, body, %{"scopes" => ["executions.submit"]})
      assert json_response(hidden, 403)["error"]["code"] == "execution_not_readable"
      refute hidden.resp_body =~ id
      stranger = submit(key, body, %{"principal" => "agent:other"})
      assert json_response(stranger, 409)["error"]["code"] == "dispatch_conflict"

      assert [{_, %{"governed" => "read"}}] = entries("execution_recorded")
      other = Map.put(body, "nonce", nonce())
      assert json_response(submit(key, other), 409)["error"]["code"] == "dispatch_conflict"
      refute_received {:asked, _}
      assert executions() == 1
    end
  end

  describe "a provider that does not answer" do
    test "a lost answer fails the read, which is not sent again", %{key: key} = context do
      policy([grant()])
      answer(context, fn _ -> Process.exit(self(), :kill) end)
      body = body("incus_instance_get", @get)
      conn = submit(key, body)
      assert %{"stage" => "failed", "error" => %{"code" => "failed"}} = json_response(conn, 500)
      assert_received {:asked, _}
      assert json_response(submit(key, body), 500)["stage"] == "failed"
      refute_received {:asked, _}

      answer(context, fn _ -> {200, %{"result" => @result}} end)
      assert json_response(submit(key, body("incus_instance_get", @get)), 202)["result"]
      assert_received {:asked, _}
    end

    test "a provider that is away gets nothing", %{key: key, entry: entry, server: server} do
      policy([grant()])
      # Its last check still counts, but nobody listens any more.
      directory = pause_checks()
      ProviderFixture.stop(entry, server)
      conn = submit(key, body("incus_instance_get", @get))
      assert %{"stage" => "failed", "error" => error} = json_response(conn, 404)
      assert error["code"] == "unavailable"
      assert [{_, %{"code" => "unavailable"}}] = entries("capability_outcome")

      # The next check withdraws it.
      :sys.replace_state(Providers, &%{&1 | directory: directory})
      send(Providers, :check)
      until(fn -> Providers.status()["exos-incus"] != :active end)
      assert listed(key) == []
      assert {_, _} = refused(submit(key, body("incus_instance_get", @get)), 403)
    end

    test "a provider that was disabled after the receipt is not asked", %{key: key, root: root} do
      policy([grant()])
      task = submit_until_slot(key, body("incus_instance_get", @get))
      ProviderFixture.disable(root, "exos-incus")
      until(fn -> Providers.status() == %{} end)
      :sys.resume(Budget)
      conn = Task.await(task)
      assert %{"stage" => "denied", "error" => error} = json_response(conn, 404)
      assert error["code"] == "unavailable"
      assert [{_, %{"code" => "revoked"}}] = entries("capability_outcome")
      refute_received {:asked, _}
    end

    test "each refusal has a code and none of the provider's words", %{key: key} = context do
      policy([grant()])
      refusal = fn kind -> %{"kind" => kind, "message" => "no #{@name}"} end

      cases = [
        {422, %{"kind" => "read_refused", "refusal" => refusal.("not_found")}, 404, "not_found"},
        {422, %{"kind" => "read_refused", "refusal" => refusal.(@value)}, 500, "failed"},
        {422, refusal.("result_too_large"), 429, "limit_exceeded"},
        {503, refusal.("busy"), 429, "limit_exceeded"},
        {409, refusal.("binding_mismatch"), 404, "unavailable"},
        {500, refusal.("internal"), 500, "failed"}
      ]

      for {status, error, answered, code} <- cases do
        answer(context, fn _ -> {status, %{"error" => error}} end)
        conn = submit(key, body("incus_instance_get", @get))
        assert %{"stage" => "failed", "error" => error} = json_response(conn, answered)
        assert error == %{"code" => code, "retryable" => false}
        assert_received {:asked, _}
      end

      # A result that does not fit the contract is withheld.
      answer(context, fn _ -> {200, %{"result" => [@value]}} end)
      conn = submit(key, body("incus_instance_get", @get))
      assert json_response(conn, 500)["error"]["code"] == "failed"
      refute conn.resp_body =~ @value
    end

    test "the caller's deadline ends the read before the time limit does", context do
      %{key: key} = context
      policy([grant()])
      limit = 30_000
      ExOS.DataCase.dispatch_limits(%{timeout_ms: limit})
      # It never answers, so only the deadline or the time limit can end the read.
      answer(context, fn _ -> Process.sleep(:infinity) end)
      started = now()
      deadline = started + 3_000
      conn = submit(key, body("incus_instance_get", @get), %{"deadline" => deadline})
      ended = now()
      assert_received {:asked, _}
      assert json_response(conn, 500)["error"]["code"] == "failed"
      assert ended >= deadline
      assert ended < started + limit
      assert [{_, %{"code" => "failed"}}] = entries("capability_outcome")
    end

    test "a result that is recorded after the deadline is withheld", %{key: key} = context do
      policy([grant()])
      deadline = now() + 3_000
      on_exit(fn -> :sys.resume(Journal.Writer) end)

      # The answer is in time, but the journal takes the outcome too late.
      answer(context, fn _ ->
        :ok = :sys.suspend(Journal.Writer)
        {200, %{"result" => @result}}
      end)

      body = body("incus_instance_get", @get)
      task = Task.async(fn -> submit(key, body, %{"deadline" => deadline}) end)
      assert_receive {:asked, _}, 5_000
      Process.sleep(max(deadline - now() + 50, 0))
      :sys.resume(Journal.Writer)
      conn = Task.await(task)
      # The read ran, so the answer may not claim that nothing is recorded.
      assert json_response(conn, 403)["error"]["code"] == "execution_not_readable"
      refute conn.resp_body =~ @value
      assert [{_, %{"code" => "ok"}}] = entries("capability_outcome")
    end
  end

  test "a read takes one of the caller's slots", %{key: key} = context do
    policy([grant()])
    ExOS.DataCase.dispatch_limits(%{per_principal: 1})
    test = self()

    answer(context, fn _ ->
      send(test, {:waiting, self()})
      receive do: (:finish -> {200, %{"result" => @result}})
    end)

    first = Task.async(fn -> submit(key, body("incus_instance_get", @get)) end)
    assert_receive {:waiting, provider}, 5_000
    conn = submit(key, body("incus_instance_get", @get))
    assert %{"stage" => "denied", "error" => error} = json_response(conn, 429)
    assert error["code"] == "limit_exceeded"
    send(provider, :finish)
    assert json_response(Task.await(first), 202)["result"]
  end

  test "a read that finds no free worker after its intent ends as failed", %{key: key} do
    policy([grant()])
    test = self()

    # The write of the intent is the first change of the recorded execution.
    fill = fn _, _, %{query: query}, _ ->
      if query =~ ~s(UPDATE "executions") do
        for _ <- 1..64,
            {:ok, pid} <- [
              Task.Supervisor.start_child(ExOS.DispatchWorkers, Process, :sleep, [:infinity])
            ],
            do: send(test, {:filled, pid})
      end
    end

    :ok = :telemetry.attach("fill-workers", [:ex_os, :repo, :query], fill, nil)
    on_exit(fn -> :telemetry.detach("fill-workers") end)
    conn = submit(key, body("incus_instance_get", @get))
    :telemetry.detach("fill-workers")
    assert_received {:filled, first}

    for pid <- [first | filled()],
        do: Task.Supervisor.terminate_child(ExOS.DispatchWorkers, pid)

    assert %{"stage" => "failed", "execution_id" => id, "error" => error} =
             json_response(conn, 429)

    assert error == %{"code" => "limit_exceeded", "retryable" => false}
    assert %{"stage" => "failed"} = json_response(look(key, "/executions/" <> id), 200)
    assert [_] = entries("capability_intent")
    assert [{_, %{"code" => "limit_exceeded"}}] = entries("capability_outcome")
    refute_received {:asked, _}
    assert {:ok, _} = Replay.verify()
  end

  defp filled do
    receive do
      {:filled, pid} -> [pid | filled()]
    after
      0 -> []
    end
  end

  test "a journal that cannot append refuses the read", %{key: key} do
    policy([grant()])
    bytes = Jason.encode!(body("incus_instance_get", @get))
    conn = delivery(key, "POST", "/executions", bytes, %{})
    conn = unwritable(fn -> post(conn, "/executions", bytes) end)
    assert json_response(conn, 503)["error"]["code"] == "journal_unavailable"
    refute_received {:asked, _}
    assert executions() == 0
  end

  test "without a reader key nothing is recorded or asked", %{key: key} do
    policy([grant()])
    {:ok, seed} = Keys.current()
    :ok = Keys.put(%{seed | reader: nil})
    conn = submit(key, body("incus_instance_get", @get))
    assert json_response(conn, 503)["error"]["code"] == "reader_key_unavailable"
    refute_received {:asked, _}
    assert executions() == 0
  end

  test "many large reads leave the content of an earlier write in the journal", context do
    %{key: key} = context
    # No provider offers it, so it stays recorded.
    write = {"incus_instance_update", "1", @get}
    listed = %{read_own: true, submit: [write]}
    Application.put_env(:exos, Executions, %{{"macus", @agent, host_id()} => listed})
    written = body("incus_instance_update", @get)
    assert json_response(submit(key, written), 202)["stage"] == "recorded"

    policy([grant()])
    # As in the plan's example, the results are four times the budget.
    Application.put_env(:exos, Retention, free_bytes: 0, content_bytes: 2 * 1_048_576)
    large = %{"item" => String.duplicate("x", 262_000)}
    answer(context, fn _ -> {200, %{"result" => large}} end)

    for _ <- 1..32 do
      assert json_response(submit(key, body("incus_instance_get", @get)), 202)["result"] == large
    end

    :ok = Retention.sweep()
    assert [{request, _} | _] = entries("request")
    assert request |> open_content() |> Jason.decode!() == written
    stored = Repo.one!(from c in Content, select: sum(fragment("length(?)", c.sealed)))
    assert stored < 33 * 8_192
  end

  test "an operator follows the read and sees neither its input nor its result", %{key: key} do
    policy([grant()])
    json_response(submit(key, body("incus_instance_get", @get)), 202)
    operator = %{"principal" => "operator", "scopes" => ["journal.read"]}
    conn = look(key, "/activity?after=0", operator)
    stages = for e <- json_response(conn, 200)["events"], do: e["payload"]["stage"]
    assert stages == ["recorded", "running", "succeeded"]
    journal = look(key, "/journal", operator)
    assert journal.resp_body =~ "incus_instance_get"
    for conn <- [conn, journal], mark <- [@name, @value], do: refute(conn.resp_body =~ mark)
    [{_, %{"correlation_id" => id}}] = entries("capability_intent")
    {:ok, ^id} = UUIDv7.cast(id)

    caller = %{
      gateway: "macus",
      principal: "operator",
      target: host_id(),
      scopes: ["journal.read"]
    }

    assert {:ok, [intent, outcome]} = Audit.lookup(caller, id)
    assert {intent.namespace, outcome.namespace} == {"agents", "agents"}
    refute is_map_key(intent.metadata, "project")
    assert %{"length" => _, "sha256" => _} = outcome.metadata["result"]
  end
end
