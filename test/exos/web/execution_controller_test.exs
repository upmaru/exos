defmodule ExOS.Web.ExecutionControllerTest do
  use ExOS.ConnCase

  import Ecto.Query, only: [from: 2, where: 2]
  import ExOS.JournalFixtures, only: [cut!: 4, drop_contents: 0, expire_claims: 0, unwritable: 1]

  alias ExOS.{Admission, Dispatcher, Executions, GatewayReadFixture, Journal, Repo, UUIDv7}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Audit, Registry, Runtime}
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.GovernedFixture
  alias ExOS.Journal.{Checkpoint, Entry, Replay, Retention, Signer, Storage}
  alias ExOS.Policy.Store
  alias Teals.MLDSA65

  defmodule WaitingRead do
    defdelegate descriptor(), to: GatewayReadFixture

    def execute(context, input) do
      send(GatewayReadFixture, {:waiting, self()})

      receive do
        :finish -> GatewayReadFixture.execute(context, input)
      end
    end
  end

  defmodule Destructive do
    def descriptor do
      %{
        GatewayReadFixture.descriptor()
        | effects: :destructive,
          approval: :required,
          idempotent: false,
          rollback: :unsupported
      }
    end

    defdelegate execute(context, input), to: GatewayReadFixture
  end

  @input %{"name" => "private-workload-name"}
  @step %{
    "step_id" => "create",
    "operation_id" => "incus_instance_create",
    "contract_version" => "1",
    "input" => @input
  }
  @nonce "bm9uY2Utbm9uY2Utbm9uYw"
  @submission %{
    "dispatch_id" => "dispatch-first",
    "nonce" => @nonce,
    "steps" => [@step]
  }
  @scopes ["executions.read", "executions.submit"]

  setup do
    {public, private} = keypair()
    :ok = Keys.put(seed(public))
    previous = Application.fetch_env(:exos, Executions)
    grants = %{read_own: true, submit: [{"incus_instance_create", "1", @input}]}

    Application.put_env(:exos, Executions, %{
      {"macus", "owner", host_id()} => grants,
      {"macus", "other", host_id()} => grants
    })

    on_exit(fn ->
      Keys.put({:error, :no_seed})

      case previous do
        {:ok, config} -> Application.put_env(:exos, Executions, config)
        :error -> Application.delete_env(:exos, Executions)
      end
    end)

    {:ok, key: private}
  end

  defp delivery(key, method, path, bytes, extra) do
    headers = if method == "POST", do: [{"content-type", "application/json"}], else: []
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    claims =
      claims(
        Map.merge(
          %{
            "host" => "macus.internal",
            "method" => method,
            "path" => path,
            "api_version" => "1",
            "scopes" => @scopes,
            "headers_sha256" => Headers.sha256(headers),
            "body" => %{"length" => byte_size(bytes), "sha256" => digest}
          },
          extra
        )
      )

    request = signed_request(claims, key, headers)
    {:ok, admitted} = Admission.admit(request)

    conn =
      build_conn()
      |> Map.put(:host, claims["host"])
      |> put_req_header("exos-assertion", request.assertion)
      |> put_req_header("exos-journal-sequence", to_string(admitted.journal_sequence))
      |> put_req_header("exos-principal", "forged")
      |> put_req_header("content-length", to_string(byte_size(bytes)))

    Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
  end

  defp submit(key, body \\ @submission, extra \\ %{}) do
    bytes = Jason.encode!(body)
    delivery(key, "POST", "/executions", bytes, extra) |> post("/executions", bytes)
  end

  defp status(key, path, extra \\ %{}) do
    delivery(key, "GET", path, "", extra) |> get(path)
  end

  describe "journal reads" do
    setup do
      prior = Application.fetch_env(:exos, Audit)
      Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})

      on_exit(fn ->
        case prior do
          :error -> Application.delete_env(:exos, Audit)
          {:ok, x} -> Application.put_env(:exos, Audit, x)
        end
      end)
    end

    test "own pages hide other principals and operator pages require both grants", %{key: key} do
      assert %{"execution_id" => id} = json_response(submit(key), 202)

      assert %{
               "entries" => [
                 %{"kind" => "request", "metadata" => %{"execution_id" => ^id}},
                 %{"kind" => "execution_recorded", "metadata" => %{"execution_id" => ^id}}
               ]
             } =
               json_response(status(key, "/journal"), 200)

      assert %{"entries" => []} =
               json_response(status(key, "/journal", %{"principal" => "other"}), 200)

      query = %{"scopes" => ["journal.read"]}
      assert json_response(status(key, "/journal", Map.put(query, "principal", "other")), 403)
      assert json_response(status(key, "/journal?after=01", query), 400)
      assert json_response(status(key, "/journal?after=1&after=0", query), 400)
      response = status(key, "/journal?after=1", query)
      assert get_resp_header(response, "cache-control") == ["no-store"]
      assert %{"entries" => [%{"sequence" => 2} | _]} = json_response(response, 200)
      refute response.resp_body =~ "private-workload-name"
      assert json_response(status(key, "/journal/checkpoint"), 403)
      assert json_response(status(key, "/journal/checkpoint", query), 503)
    end

    @tag :tmp_dir
    test "a separately provisioned host signs periodic and requested checkpoints", %{
      key: key,
      tmp_dir: dir
    } do
      {:ok, handle, der} = MLDSA65.generate_key()
      {:ok, public} = MLDSA65.public_key(handle)
      file = Path.join(dir, "host.der")
      on_exit(fn -> File.rm(file) end)
      File.write!(file, der)
      pid = start_supervised!({Signer, file: file})
      send(pid, :tick)
      query = %{"scopes" => ["journal.read"]}
      cp = json_response(status(key, "/journal/checkpoint", query), 200)
      assert cp["host"] == host_id()
      assert cp["sequence"] == 3
      %{"entries" => rows} = json_response(status(key, "/journal", query), 200)
      assert :ok = Checkpoint.advance(host_id(), public, nil, cp, Enum.take(rows, 3))
    end

    test "a page scans a fixed window and never exposes another target", %{key: key} do
      for _ <- 1..64, do: Journal.append(%{kind: "policy", target: "elsewhere"})

      assert %{"after" => 64, "entries" => [], "more" => true} =
               json_response(status(key, "/journal", %{"scopes" => ["journal.read"]}), 200)
    end
  end

  describe "a governed read through the gateway" do
    setup do
      GatewayReadFixture.install()
      start_supervised!({GovernedFixture, self()})
      :ok = Registry.register(GovernedFixture.Read)
      on_exit(fn -> Registry.withdraw("fixture.inspect") end)
      input = %{"project" => "agents", "name" => "one"}
      grants = Application.fetch_env!(:exos, Dispatcher)

      Application.put_env(
        :exos,
        Dispatcher,
        Map.put(grants, {"macus", "owner", host_id(), "fixture.inspect", "1"}, [
          %{permissions: ["incus.read"], resources: %{"project" => "agents"}}
        ])
      )

      GatewayReadFixture.grant([
        {"fixture.inspect", "1", input},
        {"fixture.read", "1", GatewayReadFixture.input()}
      ])

      start_supervised!({Store, mode: :standalone, issuer: "operator", target: host_id()})
      governed = %{"operation_id" => "fixture.inspect", "input" => input}
      scopes = %{"scopes" => Enum.sort(["incus.read" | GatewayReadFixture.scopes()])}
      {:ok, governed: governed, scopes: scopes}
    end

    defp activate(revision, grants) do
      overrides = %{"target" => host_id(), "revision" => revision, "grants" => grants}
      {:ok, :activated} = Store.activate(GovernedFixture.document("standalone", overrides))
    end

    test "keeps its policy identity in the receipt's history until a cut removes it", %{
      key: key,
      governed: governed,
      scopes: scopes
    } do
      # One receipt from before there was a policy.
      assert json_response(read(key, %{}, scopes, "before"), 202)["stage"] == "succeeded"

      grant =
        GovernedFixture.grant(%{"principals" => ["owner"], "targets" => [host_id()]})

      activate(1, [grant])

      assert %{"stage" => "succeeded", "result" => %{"done" => true}} =
               json_response(read(key, governed, scopes, "admitted"), 202)

      # The host lists this read of ExOS core, and its contract declares the field.
      %{namespace: "agents", journal_sequence: outcome} =
        Repo.get_by!(Execution, dispatch_id: "admitted")

      assert Repo.get!(Entry, outcome).namespace == "agents"
      assert Repo.get_by!(Execution, dispatch_id: "before").namespace == nil

      activate(2, [])
      refused = json_response(read(key, governed, scopes, "refused"), 404)
      assert refused["error"]["code"] == "unavailable"
      assert_received {:called, _, _}
      refute_received {:called, _, _}

      %{"entries" => entries} = json_response(status(key, "/journal"), 200)
      decided = for %{"kind" => "capability_" <> kind} = e <- entries, do: {kind, e["metadata"]}

      assert [
               {"intent", old_intent},
               {"outcome", old_outcome},
               {"intent", %{"policy" => %{"issuer" => "operator", "revision" => 1} = first}},
               {"outcome", %{"policy" => first, "code" => "ok"}},
               {"denied",
                %{
                  "policy" => %{"revision" => 2},
                  "policy_reason" => "operation_not_granted",
                  "policy_layer" => "standalone"
                }}
             ] = decided

      refute is_map_key(old_intent, "policy") or is_map_key(old_outcome, "policy")
      assert {:ok, _} = Replay.rebuild()

      # A gateway verifies the chain and the cut over both kinds of entry.
      drop_contents()
      expire_claims()
      last = Repo.one!(from e in Execution, select: max(e.journal_sequence))
      cut!(host_id(), keypair(), key, last)
      assert Repo.aggregate(Execution, :count) == 0
      assert {:ok, _} = Replay.verify()
    end
  end

  describe "gateway capability dispatch" do
    setup do
      GatewayReadFixture.install()
      :ok
    end

    test "signed discovery exposes only granted environment IDs and rechecks grants", %{key: key} do
      previous = Application.fetch_env(:exos, ExOS.Environment)
      :ok = Registry.register(ExOS.Environment.List)
      :ok = Registry.register(ExOS.Environment.Describe)

      on_exit(fn ->
        Registry.withdraw("environment.list")
        Registry.withdraw("environment.describe")

        case previous do
          {:ok, value} -> Application.put_env(:exos, ExOS.Environment, value)
          :error -> Application.delete_env(:exos, ExOS.Environment)
        end
      end)

      entry = %{os: "linux", architecture: "arm64", kind: "guest", ready: true, operations: %{}}

      Application.put_env(:exos, ExOS.Environment, %{
        host_id() => %{"linux-dev" => entry, "hidden" => entry}
      })

      input = %{"environment" => "linux-dev"}
      list = %{"operation_id" => "environment.list", "input" => %{}}
      describe = %{"operation_id" => "environment.describe", "input" => input}
      list_grant = {"macus", "owner", host_id(), "environment.list", "1"}
      describe_grant = {"macus", "owner", host_id(), "environment.describe", "1"}

      Application.put_env(:exos, Dispatcher, %{
        list_grant => ["environment.read"],
        describe_grant => [%{permissions: ["environment.read"], resources: input}]
      })

      GatewayReadFixture.grant([
        {"environment.list", "1", %{}},
        {"environment.describe", "1", input}
      ])

      scopes = %{"scopes" => ["environment.read" | @scopes]}

      for op <- ["environment.list", "environment.describe"] do
        query = Jason.encode!(%{"nonce" => nonce(), "query" => op})
        conn = delivery(key, "POST", "/catalog/search", query, scopes)
        response = post(conn, "/catalog/search", query)

        assert %{"results" => [%{"operation_id" => ^op, "contract_version" => "1"}]} =
                 json_response(response, 200)

        refute response.resp_body =~ "linux-dev"
        refute response.resp_body =~ "hidden"
      end

      assert %{"result" => %{"environments" => ["linux-dev"]}} =
               json_response(read(key, list, scopes, "list"), 202)

      assert %{"result" => %{"environment" => "linux-dev", "kind" => "guest", "ready" => true}} =
               json_response(read(key, describe, scopes, "detail"), 202)

      Application.put_env(:exos, Dispatcher, %{list_grant => ["environment.read"]})

      assert %{"result" => %{"environments" => []}} =
               json_response(read(key, list, scopes, "after"), 202)

      assert %{"error" => %{"code" => "unavailable"}} =
               json_response(read(key, describe, scopes, "revoked"), 404)

      for event <- Repo.all(Entry), do: refute(event.metadata =~ "linux-dev")
    end

    test "a host sample requires the inspection scope and stays out of receipt history", %{
      key: key
    } do
      :ok = Registry.register(ExOS.Inspection.Linux)
      on_exit(fn -> Registry.withdraw("system.sample") end)
      GatewayReadFixture.grant([{"system.sample", "1", %{}}])

      Application.put_env(:exos, Dispatcher, %{
        {"macus", "owner", host_id(), "system.sample", "1"} => ["host.inspect"]
      })

      step = %{"operation_id" => "system.sample", "input" => %{}}
      denied = read(key, step, %{"scopes" => @scopes ++ ["workspace.read"]}, "denied")
      assert %{"error" => %{"code" => "unavailable"}} = json_response(denied, 404)
      refute denied.resp_body =~ "sampled_at_ms"

      response = read(key, step, %{"scopes" => @scopes ++ ["host.inspect"]}, "authorized")

      if :os.type() == {:unix, :linux} do
        assert %{"result" => %{"sampled_at_ms" => _, "uptime_available" => true}} =
                 json_response(response, 202)

        [path] = get_resp_header(response, "location")
        refute Map.has_key?(json_response(status(key, path), 200), "result")
      else
        assert %{"stage" => "failed", "error" => %{"code" => "unavailable"}} =
                 json_response(response, 404)
      end

      for event <- Repo.all(Entry), do: refute(event.metadata =~ "sampled_at_ms")
    end

    test "only the original authorized v2 submission releases service and BEAM readings", %{
      key: key
    } do
      :ok = Registry.register(ExOS.Inspection.Host)
      on_exit(fn -> Registry.withdraw("system.sample") end)
      step = %{"operation_id" => "system.sample", "contract_version" => "2", "input" => %{}}
      scopes = %{"scopes" => @scopes ++ ["host.inspect"]}

      Application.put_env(:exos, Dispatcher, %{
        {"macus", "owner", host_id(), "system.sample", "2"} => ["host.inspect"]
      })

      GatewayReadFixture.grant([{"system.sample", "1", %{}}])

      assert %{"error" => %{"code" => "execution_forbidden"}} =
               json_response(read(key, step, scopes), 403)

      grant = %{read_own: true, submit: [{"system.sample", "2", %{}}]}

      Application.put_env(:exos, Executions, %{
        {"macus", "owner", host_id()} => grant,
        {"macus", "workspace", host_id()} => grant
      })

      workspace = %{"principal" => "workspace", "scopes" => @scopes ++ ["workspace.read"]}
      denied = json_response(read(key, step, workspace, "denied"), 404)
      assert denied["error"]["code"] == "unavailable"
      refute Map.has_key?(denied, "result")

      response = read(key, step, scopes)

      if :os.type() == {:unix, :linux} do
        assert %{
                 "result" => %{
                   "service_state" => "running",
                   "beam_process_count" => count,
                   "uptime_available" => true
                 }
               } = json_response(response, 202)

        assert is_integer(count) and count > 0
        [path] = get_resp_header(response, "location")
        refute Map.has_key?(json_response(status(key, path), 200), "result")
        refute Map.has_key?(json_response(read(key, step, scopes), 202), "result")
      else
        assert %{"error" => %{"code" => "unavailable"}} = json_response(response, 404)
      end

      for event <- Repo.all(Entry) do
        refute event.metadata =~ "service_state"
        refute event.metadata =~ "beam_process_count"
      end
    end

    test "one delivery returns the read result and read-only retries recover metadata", %{
      key: key
    } do
      response = read(key)
      assert get_resp_header(response, "cache-control") == ["no-store"]

      assert %{
               "stage" => "succeeded",
               "result" => %{"value" => "private-result"},
               "execution_id" => id,
               "correlation_id" => id,
               "journal_sequence" => seq
             } =
               receipt =
               json_response(response, 202)

      assert_received {:read, %{correlation_id: ^id, principal: "owner"}, %{"profile" => "alpha"}}

      assert %Execution{current_state: "succeeded", outcome_code: "ok", result: nil} =
               Repo.get!(Execution, id)

      assert %Entry{kind: "capability_outcome"} = outcome = Repo.get!(Entry, seq)
      assert %{"execution_id" => ^id, "intent_sequence" => intent_seq} = Journal.metadata(outcome)

      assert %{"decision" => "allow", "correlation_id" => ^id} =
               Journal.metadata(Repo.get!(Entry, intent_seq))

      for event <- Repo.all(Entry) do
        refute event.metadata =~ "private-result"
        refute event.metadata =~ "alpha"
      end

      [path] = get_resp_header(response, "location")
      Application.delete_env(:exos, Dispatcher)
      GatewayReadFixture.grant([])
      metadata = Map.delete(receipt, "result")
      assert json_response(status(key, path), 200) == metadata
      assert json_response(read(key, %{}, %{"scopes" => ["executions.read"]}), 202) == metadata
      assert json_response(read(key, %{"input" => %{}}), 409)
      refute_received {:read, _, _}
    end

    test "a lost receipt blocks dispatch until replay restores the original result", %{key: key} do
      assert %{"execution_id" => id} = json_response(read(key), 202)
      assert_received {:read, _, _}
      before = Repo.get!(Execution, id)
      Repo.delete_all(Execution)
      assert json_response(read(key), 503)
      assert {:ok, _} = Replay.rebuild()
      assert Repo.get!(Execution, id) == before
      assert %{"execution_id" => ^id, "stage" => "succeeded"} = json_response(read(key), 202)
      refute_received {:read, _, _}
    end

    test "concurrent fresh admissions run the handler and release its payload only once", %{
      key: key
    } do
      responses =
        1..6
        |> Task.async_stream(fn _ -> json_response(read(key), 202) end, max_concurrency: 6)
        |> Enum.map(fn {:ok, response} -> response end)

      assert [_] = Enum.uniq_by(responses, & &1["execution_id"])
      assert Enum.count(responses, &Map.has_key?(&1, "result")) == 1
      assert_received {:read, _, _}
      refute_received {:read, _, _}
      assert Repo.one!(Execution).current_state == "succeeded"
    end

    test "local and gateway decisions agree on malformed, hidden and wrong-resource calls", %{
      key: key
    } do
      caller = %{
        gateway: "macus",
        principal: "owner",
        target: host_id(),
        scopes: GatewayReadFixture.scopes()
      }

      for {op, input, code, http} <- [
            {"fixture.read", %{"profile" => 123}, :invalid_input, 400},
            {"fixture.read", %{"profile" => "other"}, :unavailable, 404},
            {"fixture.hidden", %{}, :unavailable, 404}
          ] do
        GatewayReadFixture.grant([{op, "1", input}])
        assert {:error, %{code: ^code}} = Dispatcher.dispatch(caller, op, "1", input)
        response = read(key, %{"operation_id" => op, "input" => input}, %{}, assertion_id())

        assert %{"stage" => "denied", "error" => %{"code" => reason}, "correlation_id" => id} =
                 json_response(response, http)

        assert reason == Atom.to_string(code)
        assert Repo.get!(Execution, id).outcome_code == reason
        refute response.resp_body =~ op
      end

      refute_received {:read, _, _}
      refute Repo.get_by(Entry, kind: "capability_intent")
    end

    test "a grant revoked after catalog search blocks a direct submission", %{key: key} do
      query = Jason.encode!(%{"nonce" => nonce(), "query" => "fixture.read"})

      conn =
        delivery(key, "POST", "/catalog/search", query, %{"scopes" => GatewayReadFixture.scopes()})

      assert %{"results" => [%{"operation_id" => "fixture.read"}]} =
               json_response(post(conn, "/catalog/search", query), 200)

      Application.delete_env(:exos, Dispatcher)
      assert %{"error" => %{"code" => "unavailable"}} = json_response(read(key), 404)
      refute_received {:read, _, _}
    end

    test "signed scopes and contract versions are independent of intake permission", %{key: key} do
      assert %{"error" => %{"code" => "unsupported_execution_api"}} =
               json_response(read(key, %{}, %{"api_version" => "2"}), 400)

      assert Repo.aggregate(Execution, :count) == 0

      assert %{"error" => %{"code" => "unavailable"}} =
               json_response(read(key, %{}, %{"scopes" => @scopes}), 404)

      GatewayReadFixture.grant([{"fixture.read", "2", GatewayReadFixture.input()}])

      assert %{"error" => %{"code" => "unavailable"}} =
               json_response(read(key, %{"contract_version" => "2"}, %{}, "other-version"), 404)

      refute_received {:read, _, _}
    end

    test "withdrawal during a read withholds output and a running receipt cannot replay", %{
      key: key
    } do
      :ok = Registry.withdraw("fixture.read")
      :ok = Registry.register(WaitingRead)
      task = Task.async(fn -> read(key) end)
      assert_receive {:waiting, worker}, 1_000
      assert %{"stage" => "running", "correlation_id" => id} = json_response(read(key), 202)
      Application.delete_env(:exos, Dispatcher)
      send(worker, :finish)
      response = Task.await(task)
      # The read ran, so the answer may not claim that nothing is recorded.
      assert %{"error" => %{"code" => "execution_not_readable"}} = json_response(response, 403)
      refute response.resp_body =~ "private-result"
      refute response.resp_body =~ id
      assert_received {:read, %{correlation_id: ^id}, _}
      refute_received {:waiting, _}
      assert %{"stage" => "succeeded"} = json_response(read(key), 202)
    end

    test "a repeated read or write of ExOS core is looked up before any permission", %{key: key} do
      executions = Application.fetch_env!(:exos, Executions)
      first = json_response(read(key), 202)
      assert_received {:read, _, _}
      approved_dispatches(["write"])
      written = json_response(read(key, %{}, mutation_scopes(), "write"), 202)
      assert %{"stage" => "succeeded"} = written
      assert_received {:read, _, _}
      :ok = Registry.withdraw("fixture.read")
      Application.delete_env(:exos, Dispatcher)
      GatewayReadFixture.grant([])

      for {dispatch, recorded} <- [{"read-once", first}, {"write", written}] do
        shown = Map.delete(recorded, "result")
        repeated = &read(key, %{}, &1, dispatch)
        code = &json_response(&1, &2)["error"]["code"]
        assert json_response(repeated.(%{"scopes" => ["executions.read"]}), 202) == shown

        # Without the scope, and without the host's entry for the caller.
        hidden = repeated.(%{"scopes" => ["executions.submit"]})
        assert code.(hidden, 403) == "execution_not_readable"
        refute hidden.resp_body =~ recorded["execution_id"]
        Application.put_env(:exos, Executions, %{})
        assert code.(repeated.(%{}), 403) == "execution_not_readable"
        assert code.(repeated.(%{"principal" => "other"}), 409) == "dispatch_conflict"

        assert code.(read(key, %{"input" => %{}}, %{}, dispatch), 409) == "dispatch_conflict"
        assert code.(read(key, %{}, %{}, "never-" <> dispatch), 403) == "execution_forbidden"
        Application.put_env(:exos, Executions, executions)
      end

      assert Repo.aggregate(Execution, :count) == 2
      refute_received {:read, _, _}
    end

    test "an intake grant cannot approve a destructive capability", %{key: key} do
      :ok = Registry.withdraw("fixture.read")
      :ok = Registry.register(Destructive)
      assert %{"error" => %{"code" => "approval_required"}} = json_response(read(key), 403)
      refute_received {:read, _, _}
      refute Repo.get_by(Entry, kind: "capability_intent")
    end

    test "a signed mutation consumes one operator decision and only returns the first result", %{
      key: key
    } do
      id = approved_dispatches(["read-once", "another", "no-scope"])
      scopes = mutation_scopes()
      assert json_response(read(key, %{"approval_id" => id}, scopes), 400)
      assert json_response(read(key, %{}, %{}, "no-scope"), 403)
      assert json_response(read(key, %{}, scopes, "not-bound"), 403)
      refute_received {:read, _, _}
      assert is_nil(Repo.get!(Approval, id).intent_sequence)

      response = read(key, %{}, scopes)

      assert %{
               "stage" => "succeeded",
               "execution_id" => execution,
               "result" => %{"value" => "private-result"}
             } =
               json_response(response, 202)

      assert_received {:read, %{correlation_id: ^execution}, _}
      refute response.resp_body =~ id
      refute status(key, "/journal").resp_body =~ id
      intent = Repo.get!(Approval, id).intent_sequence

      assert %{"execution_id" => ^execution, "approval_id" => ^id, "step_id" => "read"} =
               Repo.get_by!(Entry, sequence: intent) |> Journal.metadata()

      assert {:ok, _} = Replay.verify()

      assert %{"execution_id" => ^execution, "stage" => "succeeded"} =
               replay = json_response(read(key), 202)

      refute Map.has_key?(replay, "result")

      assert %{"error" => %{"code" => "approval_required"}} =
               json_response(read(key, %{}, scopes, "another"), 403)

      refute_received {:read, _, _}
    end

    test "a different requester cannot consume the host decision even with matching grants", %{
      key: key
    } do
      id = approved_dispatches(["substituted", "original"])

      for policy <- [Dispatcher, Executions] do
        grants = Application.fetch_env!(:exos, policy)
        [{binding, grant}] = Map.to_list(grants)
        Application.put_env(:exos, policy, Map.put(grants, put_elem(binding, 1, "other"), grant))
      end

      other = Map.put(mutation_scopes(), "principal", "other")
      assert json_response(read(key, %{}, other, "substituted"), 403)
      assert is_nil(Repo.get!(Approval, id).intent_sequence)
      refute_received {:read, _, _}

      assert %{"stage" => "succeeded"} =
               json_response(read(key, %{}, mutation_scopes(), "original"), 202)
    end

    test "a lost write outcome is reconciled without replaying the mutation", %{key: key} do
      id = approved_dispatches(["read-once", "another"])
      block_stage("succeeded")
      response = read(key, %{}, mutation_scopes())
      assert %{"stage" => "running", "execution_id" => execution} = json_response(response, 202)
      refute response.resp_body =~ "private-result"
      assert_received {:read, %{correlation_id: ^execution}, _}
      assert Repo.get!(Approval, id).intent_sequence
      Repo.query!("DROP TRIGGER block_stage")
      :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
      assert %{"stage" => "indeterminate"} = json_response(read(key), 500)
      assert {:ok, _} = Replay.verify()
      :ok = Registry.register(Destructive)
      assert json_response(read(key, %{}, mutation_scopes(), "another"), 403)
      refute_received {:read, _, _}
    end

    test "an intent projection failure rolls back consumption of a signed mutation", %{key: key} do
      id = approved_dispatches(["read-once"])
      block_stage("running")
      assert json_response(read(key, %{}, mutation_scopes()), 503)
      assert is_nil(Repo.get!(Approval, id).intent_sequence)
      assert Repo.one!(Execution).current_state == "recorded"
      refute Repo.get_by(Entry, kind: "capability_intent")
      refute_received {:read, _, _}
    end

    test "withdrawal of a deciding principal blocks the signed mutation", %{key: key} do
      id = approved_dispatches(["read-once"])
      Application.delete_env(:exos, Approvals)
      assert json_response(read(key, %{}, mutation_scopes()), 403)
      assert is_nil(Repo.get!(Approval, id).intent_sequence)
      refute_received {:read, _, _}
    end

    test "the dispatcher withholds oversized results and records the limit", %{key: key} do
      ExOS.DataCase.dispatch_limits(%{max_output_bytes: 1})
      response = read(key)

      assert %{"stage" => "failed", "error" => %{"code" => "limit_exceeded"}} =
               receipt = json_response(response, 429)

      refute response.resp_body =~ "private-result"
      assert_received {:read, _, _}
      assert json_response(read(key), 429) == receipt
      refute_received {:read, _, _}
    end

    test "too little free storage refuses new work and still recovers receipts", %{key: key} do
      previous = Application.fetch_env!(:exos, Retention)

      on_exit(fn ->
        Application.put_env(:exos, Retention, previous)
        Application.delete_env(:exos, Storage)
        :sys.replace_state(Retention, &%{&1 | low: false})
      end)

      first = json_response(read(key), 202)
      assert_received {:read, _, _}
      Application.put_env(:exos, Retention, free_bytes: 1_000_000_000)
      Application.put_env(:exos, Storage, fn -> {:ok, 1_000} end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"error" => %{"code" => "storage_low", "retryable" => true}} =
                 json_response(read(key, %{}, %{}, "second"), 503)
      end)

      assert json_response(read(key), 202) == Map.delete(first, "result")
      assert Repo.aggregate(Execution, :count) == 1

      caller = %{gateway: "macus", principal: "owner", target: host_id()}
      caller = Map.put(caller, :scopes, GatewayReadFixture.scopes())
      input = GatewayReadFixture.input()
      intents = Repo.aggregate(where(Entry, kind: "capability_intent"), :count)

      assert {:error, %{code: :storage_low}} =
               Dispatcher.dispatch(caller, "fixture.read", "1", input)

      assert Repo.aggregate(where(Entry, kind: "capability_intent"), :count) == intents
      :ok = Registry.withdraw("fixture.read")
      :ok = Registry.register(Destructive)
      requests = Repo.aggregate(where(Entry, kind: "approval_requested"), :count)

      assert {:error, %{code: :storage_low}} =
               Dispatcher.dry_run(caller, "fixture.read", "1", input)

      assert Repo.aggregate(where(Entry, kind: "approval_requested"), :count) == requests
      refute_received {:read, _, _}

      Registry.withdraw("fixture.read")
      :ok = Registry.register(GatewayReadFixture)
      Application.put_env(:exos, Storage, fn -> {:ok, 2_000_000_000} end)
      assert json_response(read(key, %{}, %{}, "second"), 202)["stage"] == "succeeded"
      assert_received {:read, _, _}
    end

    test "an unwritable journal refuses submissions and admission and starts no work", %{key: key} do
      body = Jason.encode!(%{@submission | "steps" => [step()]})

      conn =
        delivery(key, "POST", "/executions", body, %{"scopes" => GatewayReadFixture.scopes()})

      before = Repo.aggregate(Entry, :count)

      ExUnit.CaptureLog.capture_log(fn ->
        unwritable(fn ->
          assert %{"error" => %{"code" => "journal_unavailable", "retryable" => true}} =
                   json_response(post(conn, "/executions", body), 503)

          request = signed_request(claims(%{"principal" => "owner"}), key)
          assert {:error, %{code: :journal_unavailable}} = Admission.admit(request)
        end)
      end)

      assert Repo.aggregate(Execution, :count) == 0
      assert Repo.aggregate(Entry, :count) == before
      refute_received {:read, _, _}
      assert json_response(read(key), 202)["stage"] == "succeeded"
    end

    defp step do
      %{
        "step_id" => "read",
        "operation_id" => "fixture.read",
        "contract_version" => "1",
        "input" => GatewayReadFixture.input()
      }
    end

    test "a failed intent projection rolls back before starting work", %{key: key} do
      block_stage("running")
      assert %{"error" => %{"code" => "journal_unavailable"}} = json_response(read(key), 503)
      assert Repo.one!(Execution).current_state == "recorded"
      refute Repo.get_by(Entry, kind: "capability_intent")
      assert %{"stage" => "recorded"} = json_response(read(key), 202)
      refute_received {:read, _, _}
    end

    test "a lost outcome is reconciled into the original receipt without re-execution", %{
      key: key
    } do
      block_stage("succeeded")
      assert %{"error" => %{"code" => "journal_unavailable"}} = json_response(read(key), 503)
      assert_received {:read, %{correlation_id: id}, _}
      assert Repo.get!(Execution, id).current_state == "running"
      refute Repo.get_by(Entry, kind: "capability_outcome")
      Repo.query!("DROP TRIGGER block_stage")
      :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
      {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
      :ok = Registry.register(GatewayReadFixture)

      assert %{
               "stage" => "indeterminate",
               "correlation_id" => ^id,
               "error" => %{"code" => "indeterminate"}
             } =
               receipt =
               json_response(status(key, "/executions/" <> id), 200)

      assert json_response(read(key), 500) == receipt
      assert {:ok, _} = Journal.verify_chain()
      refute_received {:read, _, _}
    end
  end

  defp read(key, changes \\ %{}, extra \\ %{}, dispatch_id \\ "read-once") do
    step =
      Map.merge(
        %{
          "step_id" => "read",
          "operation_id" => "fixture.read",
          "contract_version" => "1",
          "input" => GatewayReadFixture.input()
        },
        changes
      )

    submit(
      key,
      %{"dispatch_id" => dispatch_id, "nonce" => @nonce, "steps" => [step]},
      Map.put_new(extra, "scopes", GatewayReadFixture.scopes())
    )
  end

  defp mutation_scopes do
    %{"scopes" => Enum.sort(["executions.mutate" | GatewayReadFixture.scopes()])}
  end

  defp approved_dispatches(dispatches) do
    :ok = Registry.withdraw("fixture.read")
    :ok = Registry.register(Destructive)
    previous = Application.fetch_env(:exos, Approvals)

    on_exit(fn ->
      case previous do
        {:ok, config} -> Application.put_env(:exos, Approvals, config)
        :error -> Application.delete_env(:exos, Approvals)
      end
    end)

    caller = %{
      gateway: "macus",
      principal: "owner",
      target: host_id(),
      scopes: GatewayReadFixture.scopes()
    }

    operator = %{caller | principal: "reviewer", scopes: ["approvals.decide"]}
    input = GatewayReadFixture.input()

    Application.put_env(:exos, Approvals, %{
      {"macus", "reviewer", host_id(), "fixture.read", "1"} => [
        %{permissions: operator.scopes, resources: input}
      ]
    })

    {:ok, %{result: plan}} = Dispatcher.dry_run(caller, "fixture.read", "1", input)
    {:ok, :approve} = Approvals.decide(operator, plan, :approve)
    bindings = Map.new(dispatches, &{&1, plan.approval_id})
    grants = Application.fetch_env!(:exos, Executions)
    key = {"macus", "owner", host_id()}
    Application.put_env(:exos, Executions, put_in(grants, [key, :approved], bindings))
    plan.approval_id
  end

  defp block_stage(stage) do
    Repo.query!("""
    CREATE TRIGGER block_stage BEFORE UPDATE OF current_state ON executions
    WHEN NEW.current_state = '#{stage}' BEGIN SELECT RAISE(ABORT, 'failed projection'); END
    """)
  end

  test "returns a durable, attributable receipt and an authorized status resource", %{key: key} do
    conn = submit(key)

    assert %{
             "execution_id" => id,
             "stage" => "recorded",
             "journal_sequence" => seq,
             "steps" => [%{"step_id" => "create", "stage" => "recorded"}]
           } = receipt = json_response(conn, 202)

    assert {:ok, ^id} = UUIDv7.cast(id)
    assert [path] = get_resp_header(conn, "location")
    assert path == "/executions/" <> id
    assert %Execution{principal: "owner", journal_sequence: ^seq} = Repo.get!(Execution, id)
    entry = Repo.get!(Entry, seq)
    assert entry.kind == "execution_recorded"
    assert %{"execution_id" => ^id, "admission_sequence" => 1} = Journal.metadata(entry)
    refute entry.metadata =~ "private-workload-name"
    # Admission, the reader key's policy entry, the sealed request and the receipt.
    assert {:ok, 4} = Journal.verify_chain()
    assert json_response(status(key, path), 200) == receipt

    assert %{"error" => %{"code" => "execution_not_found"}} =
             json_response(status(key, path, %{"principal" => "other"}), 404)

    assert json_response(get(build_conn(), path), 400)
  end

  test "fresh assertions recover an identical dispatch without extending the deadline", %{
    key: key
  } do
    deadline = now() + 30_000
    receipt = json_response(submit(key, @submission, %{"deadline" => deadline}), 202)
    assert receipt["deadline"] == deadline
    assert json_response(submit(key), 202) == receipt
    assert Repo.aggregate(Execution, :count) == 1
    assert Repo.get_by!(Entry, kind: "execution_recorded").sequence == receipt["journal_sequence"]
    changed = %{@submission | "steps" => [%{@step | "step_id" => "other"}]}

    for conn <- [submit(key, changed), submit(key, @submission, %{"principal" => "other"})] do
      assert %{"error" => %{"code" => "dispatch_conflict"}} = json_response(conn, 409)
      refute conn.resp_body =~ receipt["execution_id"]
    end

    # The host allowed this one, so the host also decides who reads it.
    Application.delete_env(:exos, Executions)
    assert json_response(submit(key), 403)["error"]["code"] == "execution_not_readable"
    assert json_response(status(key, "/executions/" <> receipt["execution_id"]), 403)
    assert Repo.aggregate(Execution, :count) == 1
  end

  test "concurrent deliveries with fresh assertions create one execution", %{key: key} do
    ids =
      1..5
      |> Task.async_stream(fn _ -> json_response(submit(key), 202)["execution_id"] end)
      |> Enum.map(fn {:ok, id} -> id end)

    assert [id] = Enum.uniq(ids)
    assert Repo.one!(Execution).id == id
    assert Repo.get_by!(Entry, kind: "execution_recorded")
    assert {:ok, 8} == Journal.verify_chain()
  end

  test "the verified inline body alone determines the submission", %{key: key} do
    bytes = Jason.encode!(@submission)
    conn = delivery(key, "POST", "/executions", bytes, %{})
    changed = String.replace(bytes, "first", "other")

    assert %{"error" => %{"code" => "body_integrity"}} =
             json_response(post(conn, "/executions", changed), 403)

    assert json_response(post(conn, "/executions", bytes), 401)
    assert Repo.aggregate(Execution, :count) == 0
    refute Repo.get_by(Entry, kind: "execution_recorded")
  end

  test "does not collapse duplicate keys in a signed request", %{key: key} do
    bytes = Jason.encode!(@submission) |> String.replace(~s("name":), ~s("name":"other","name":))
    conn = delivery(key, "POST", "/executions", bytes, %{})
    assert_error_sent 400, fn -> post(conn, "/executions", bytes) end
    assert Repo.aggregate(Execution, :count) == 0
  end

  test "rejects invalid envelopes, unsupported versions and routing arguments", %{key: key} do
    for invalid <- [
          [],
          [@step, @step],
          [Map.delete(@step, "step_id")],
          [Map.put(@step, "principal", "owner")],
          [%{@step | "input" => %{"target_id" => host_id()}}],
          [%{@step | "input" => %{"idempotency_key" => "private"}}]
        ] do
      assert json_response(submit(key, %{@submission | "steps" => invalid}), 400)
    end

    assert json_response(submit(key, Map.delete(@submission, "dispatch_id")), 400)

    for extra <- [%{"api_version" => "2"}, %{"generation" => 2}] do
      assert json_response(submit(key, @submission, extra), 400)
    end

    assert Repo.aggregate(Execution, :count) == 0
  end

  test "requires both signed authority and a matching host grant", %{key: key} do
    for extra <- [
          %{"scopes" => ["executions.read"]},
          %{"scopes" => ["executions.submit"]},
          %{"principal" => "unlisted"}
        ] do
      assert json_response(submit(key, @submission, extra), 403)
    end

    for changed <- [
          %{"contract_version" => "2"},
          %{"operation_id" => "unknown"},
          %{"input" => %{}}
        ] do
      assert json_response(
               submit(key, %{@submission | "steps" => [Map.merge(@step, changed)]}),
               403
             )
    end

    assert json_response(
             submit(key, @submission, %{"issued_at" => now() - 500, "deadline" => now() - 1}),
             401
           )

    Application.delete_env(:exos, Executions)
    assert json_response(submit(key), 403)
    assert Repo.aggregate(Execution, :count) == 0
  end

  test "a changed owner, deadline, step or dispatch cannot authorize a read or retry", %{key: key} do
    first = submit(key)
    [path] = get_resp_header(first, "location")
    original = Repo.one!(Execution)

    assert Journal.metadata(Repo.get!(Entry, original.journal_sequence))["dispatch_id"] ==
             "dispatch-first"

    for {field, value} <- [
          principal: "other",
          deadline: 1,
          step_id: "other",
          dispatch_id: "other",
          gateway: "other",
          target: "other"
        ] do
      Repo.update_all(Execution, set: [{field, value}])
      assert json_response(status(key, path, %{"principal" => "other"}), 503)
      assert json_response(submit(key), 503)
      assert {:ok, _} = Replay.rebuild()
      assert Repo.one!(Execution) == original
    end
  end

  test "expiry is journaled once and redelivery never reopens the receipt", %{key: key} do
    # A slow machine must still deliver the submission before this.
    deadline = now() + 2_000
    first = submit(key, @submission, %{"deadline" => deadline})
    [path] = get_resp_header(first, "location")
    id = json_response(first, 202)["execution_id"]
    Process.sleep(max(deadline - now() + 1, 0))

    assert %{"stage" => "not_submitted", "execution_id" => ^id} =
             closed = json_response(status(key, path), 200)

    assert json_response(submit(key), 202) == closed
    assert Repo.get!(Execution, id).current_state == "not_submitted"

    assert Repo.get_by!(Entry, kind: "execution_not_submitted").sequence ==
             closed["journal_sequence"]

    assert {:ok, 7} = Journal.verify_chain()
    assert {:ok, 7} = Replay.rebuild()
    assert json_response(submit(key), 202) == closed
  end

  test "a receipt removed by a verified cut never lets its dispatch run again", %{key: key} do
    GatewayReadFixture.install()
    id = json_response(read(key), 202)["execution_id"]
    assert_received {:read, _, _}
    drop_contents()
    expire_claims()
    cut!(host_id(), keypair(), key, Repo.get!(Execution, id).journal_sequence)
    assert is_nil(Repo.get(Execution, id))

    assert %{"error" => %{"code" => "dispatch_conflict"}} = json_response(read(key), 409)
    assert json_response(status(key, "/executions/" <> id), 404)
    refute_received {:read, _, _}
    assert Repo.aggregate(Execution, :count) == 0
    assert {:ok, _} = Replay.verify()
  end

  test "a conflicting receipt never grants access to another caller's execution", %{key: key} do
    id = json_response(submit(key), 202)["execution_id"]
    path = "/executions/" <> id
    record = Repo.get!(Execution, id)

    for {field, value, caller} <- [
          {:principal, "other", %{"principal" => "other"}},
          {:gateway, "other", %{}},
          {:target, "other", %{}},
          {:step_id, "other", %{}}
        ] do
      Repo.update_all(Execution, set: [{field, value}])
      refute status(key, path, caller).status == 200
      refute status(key, "/journal", caller).resp_body =~ id
      Repo.update_all(Execution, set: [{field, Map.fetch!(record, field)}])
      assert json_response(status(key, path), 200)
    end
  end

  test "a failed receipt insert rolls back its journal entry", %{key: key} do
    Repo.query!(
      "CREATE TRIGGER reject_receipt BEFORE INSERT ON executions BEGIN SELECT RAISE(ABORT, 'unavailable'); END"
    )

    assert %{"error" => %{"code" => "journal_unavailable"}} = json_response(submit(key), 503)
    assert Repo.aggregate(Execution, :count) == 0
    assert {:ok, 1} = Journal.verify_chain()
    Repo.query!("DROP TRIGGER reject_receipt")
    assert json_response(submit(key), 202)
    assert {:ok, 5} = Journal.verify_chain()
  end
end
