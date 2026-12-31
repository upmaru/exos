defmodule ExOS.Web.ApprovalDecisionTest do
  @moduledoc """
  `POST /executions/{id}/approvals` with a scripted provider: who decides a governed write,
  what they see, and what each answer means.
  """
  use ExOS.GovernedWriteCase

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.ChannelTest, only: [assert_push: 3, join: 3, refute_push: 3, socket: 3]

  alias ExOS.{Admission, Assertion, Executions, GovernedFixture, Journal, JournalFixtures, Repo}
  alias ExOS.Assertion.Headers
  alias ExOS.Capability.{Approval, Approvals, Audit, Registry}
  alias ExOS.Executions.{Execution, Pending}
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Entry, Replay, Visibility}
  alias ExOS.Policy.Store
  alias ExOS.Web.GatewaySocket

  @input %{"project" => "agents", "name" => "web"}
  @submit ~w(executions.mutate executions.read executions.submit incus.write)
  @approver ["approvals.decide"]
  @password "correct-horse-battery"

  # The same write with a value that the preview may only name.
  defmodule Secret do
    @moduledoc false
    def descriptor do
      write = GovernedFixture.Write.descriptor()
      text = %{"type" => "string", "maxLength" => 32}

      write
      |> put_in([:input_schema, "properties", "password"], text)
      |> update_in([:input_schema, "required"], &["password" | &1])
    end

    # Like the provider, it makes a plain digest of everything, the password included.
    def plan(context, input) do
      with {:ok, plan, preview} <- GovernedFixture.plan(context, input) do
        digest =
          "sha256:" <> Base.encode16(:crypto.hash(:sha256, input["password"]), case: :lower)

        {:ok, %{plan | plan_digest: digest}, preview}
      end
    end

    defdelegate execute(context, input), to: GovernedFixture
  end

  setup %{key: key} do
    provisioned(%{
      "approvers" => [approver(["agent:claude", "deputy", "owner"], ["agents", "builds"])]
    })

    policy(["deputy", "owner"])
    {:ok, key: key}
  end

  defp approver(names, projects) do
    %{
      "principals" => names,
      "targets" => [host_id()],
      "operations" => GovernedFixture.operations(),
      "namespaces" => projects
    }
  end

  @keys ~w(environment.DB_PASSWORD limits.cpu limits.memory raw.lxc security.nesting)
  defp grant(changes \\ %{}) do
    %{"namespaces" => ["agents", "builds"], "config_keys" => @keys}
    |> Map.merge(changes)
    |> GovernedFixture.grant()
  end

  defp provisioned(changes) do
    revision = System.unique_integer([:positive, :monotonic]) + 10
    fields = %{"revision" => revision, "grants" => [grant()]}
    bytes = GovernedFixture.document("baseline", Map.merge(fields, changes))
    {:ok, :activated} = Store.activate(bytes)
  end

  # The owner's document, with these approvers.
  defp policy(names, projects \\ ["agents", "builds"], changes \\ %{}) do
    approvers = if names == [], do: [], else: [approver(names, projects)]
    grants(Map.merge(%{"approvers" => approvers, "grants" => [grant()]}, changes))
  end

  defp gone(key, id) do
    [{pid, _}] = Elixir.Registry.lookup(Pending.Names, id)
    :ok = DynamicSupervisor.terminate_child(Pending.Supervisor, pid)
    %{"stage" => "awaiting_approval"} = own(key, id)
  end

  defp own(key, id) do
    claims = %{"principal" => "agent:claude", "scopes" => ["executions.read"]}
    json_response(signed(key, "GET", "/executions/" <> id, nil, claims), 200)
  end

  # All that a test does before the expiry has to fit in, also on a slow machine.
  defp short_term do
    Application.put_env(:exos, :approval_ttl_ms, 5_000)
    on_exit(fn -> Application.delete_env(:exos, :approval_ttl_ms) end)
  end

  defp expire(id), do: Process.sleep(max(Repo.get!(Approval, id).expires_at - now() + 5, 0))

  # The journal of a write that `owner` decided on ten minutes ago, with five minutes to do
  # so. How fast this test runs changes nothing about it.
  defp decided_long_ago(choice) do
    asked = now() - 600_000
    expiry = asked + 300_000
    step = %{"step_id" => "create", "operation_id" => "fixture.create"}
    receipt = Map.put(step, "governed", "write")
    id = JournalFixtures.execution("long-ago-" <> choice, asked, [], expiry, receipt)
    ids = %{"execution_id" => id, "approval_id" => id, "correlation_id" => id}

    request = %{
      "contract_version" => "1",
      "plan_sha256" => String.duplicate("c", 64),
      "issued_at" => asked,
      "expires_at" => expiry
    }

    request = request |> Map.merge(step) |> Map.merge(ids)
    JournalFixtures.append("approval_requested", request, asked)
    {:ok, _} = Replay.rebuild()

    approval = Repo.get!(Approval, id)
    descriptor = GovernedFixture.Write.descriptor()
    decision = {String.to_existing_atom(choice), %{}, nil}
    record = fn -> Approvals.record(owner(), approval, descriptor, decision, asked + 1_000) end
    {:ok, _} = Journal.Writer.run(record)
    id
  end

  defp calls do
    receive do
      {:called, _, _} -> 1 + calls()
    after
      0 -> 0
    end
  end

  defp owner do
    %{
      gateway: "macus",
      principal: "owner",
      target: host_id(),
      scopes: @approver,
      api_version: "1",
      generation: nil
    }
  end

  defp waits?(id), do: Repo.get!(Execution, id).current_state == "awaiting_approval"
  defp as(name), do: %{"principal" => name}
  defp error(conn, status), do: json_response(conn, status)["error"]

  defp preview(key, id, claims) do
    %{request_sequence: sequence} = Repo.get!(Approval, id)
    signed(key, "GET", "/journal/#{sequence}/content", nil, claims)
  end

  defp opened(id) do
    %{request_sequence: sequence} = Repo.get!(Approval, id)
    Entry |> Repo.get!(sequence) |> open_content() |> Jason.decode!()
  end

  describe "a decision" do
    test "to approve is answered once it is recorded, and starts the plan once", %{key: key} do
      id = submitted(key, @input)
      conn = post_decision(key, id, decision(id, "approve"))

      assert json_response(conn, 200) ==
               %{"execution_id" => id, "step_id" => "create", "decision" => "approve"}

      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert ended(id) == "succeeded"
      assert calls() == 1
      assert %{current_state: "consumed", approver_principal: "owner"} = Repo.get!(Approval, id)
      assert [%{"decision" => "approve", "approval_id" => ^id}] = entries("approval_decided")
      assert {:ok, _} = Replay.verify()
    end

    test "to deny ends the write", %{key: key} do
      id = submitted(key, @input)
      assert decide(key, id, decision(id, "deny")) == {:ok, "deny"}
      assert ended(id) == "not_submitted"
      assert %{"reason" => "approval_denied"} = own(key, id)
      assert calls() == 0
    end

    test "is given again with the first answer, also after the expiry and a restart",
         %{key: key} do
      choices = ["approve", "deny"]
      # Decided in time, and by now the time of both is over.
      expired = for choice <- choices, do: {decided_long_ago(choice), choice}
      for {id, _} <- expired, do: assert(Repo.get!(Approval, id).expires_at < now())
      ids = for choice <- choices, do: {submitted(key, @input), choice}

      repeat = fn ->
        for {id, choice} <- expired ++ ids,
            do: assert(decide(key, id, decision(id, choice)) == {:ok, choice})
      end

      repeat.()
      # The first answers may have been lost.
      repeat.()
      for {id, _} <- ids, do: ended(id)
      repeat.()
      restart()
      repeat.()
      # Nobody has to be an approver any more to learn what they decided.
      policy([])
      repeat.()

      assert Enum.map(entries("approval_decided"), & &1["decision"]) == choices ++ choices
      assert calls() == 1
      assert length(entries("capability_intent")) == 1
    end

    test "does not change once it is made, and others hear at once what it was", %{key: key} do
      test = self()
      id = submitted(key, @input)
      Registry.withdraw("fixture.create")

      defmodule Slow do
        defdelegate descriptor, to: GovernedFixture.Write
        defdelegate plan(context, input), to: GovernedFixture

        def execute(context, input) do
          send(Application.get_env(:exos, :slow_test), {:running, self()})
          receive do: (:go -> GovernedFixture.execute(context, input))
        end
      end

      # The plan was made for another module, so it is no longer the one that was asked about.
      :ok = Registry.register(Slow)
      assert decide(key, id, decision(id, "approve")) == {409, "approval_closed"}

      Application.put_env(:exos, :slow_test, test)
      on_exit(fn -> Application.delete_env(:exos, :slow_test) end)
      id = submitted(key, @input)
      approve(key, id)
      assert_receive {:running, worker}, 2_000

      # The write still runs, and nobody has to wait for it.
      for {name, choice} <- [{"owner", "deny"}, {"deputy", "approve"}, {"deputy", "deny"}] do
        error = error(post_decision(key, id, decision(id, choice), as(name)), 409)
        assert %{"code" => "already_decided", "decision" => "approve"} = error
        assert error["retryable"] == false
      end

      # The repeated answer starts nothing, so the provider is not even asked again.
      assert_received {:planned, _}
      approve(key, id)
      refute_receive {:planned, _}, 300
      send(worker, :go)
      assert ended(id) == "succeeded"
      assert calls() == 1
      assert length(entries("approval_decided")) == 1
    end

    test "counts for the first of two approvers who answer at once", %{key: key} do
      for _ <- 1..10 do
        id = submitted(key, @input)

        [approved, denied] =
          [{"owner", "approve"}, {"deputy", "deny"}]
          |> Enum.shuffle()
          |> Enum.map(fn {name, choice} ->
            {choice, Task.async(fn -> decide(key, id, decision(id, choice), as(name)) end)}
          end)
          |> Enum.sort()
          |> Enum.map(fn {_, task} -> Task.await(task) end)

        ended(id)

        case approved do
          {:ok, "approve"} ->
            assert denied == {409, "already_decided"}
            assert calls() == 1

          {409, "already_decided"} ->
            assert denied == {:ok, "deny"}
            assert calls() == 0
        end
      end
    end

    test "is too late once the request expired or the write ended", %{key: key} do
      [closed, crashed] = for _ <- 1..2, do: submitted(key, @input)
      :ok = Executions.close(closed, "restarted")
      assert decide(key, closed, decision(closed, "approve")) == {409, "approval_closed"}
      assert %{"reason" => "restarted"} = own(key, closed)

      # Without its process nobody has the plan, so the write can never run.
      gone(key, crashed)
      assert decide(key, crashed, decision(crashed, "approve")) == {409, "approval_closed"}
      assert %{"stage" => "not_submitted", "reason" => "restarted"} = own(key, crashed)

      # The next one has not been closed by anybody when the decision comes.
      short_term()
      lost = submitted(key, @input)
      gone(key, lost)
      timed = submitted(key, @input)
      expire(lost)
      assert waits?(lost)
      assert decide(key, lost, decision(lost, "approve")) == {409, "approval_closed"}
      assert Repo.get!(Execution, lost).reason == "expired"

      assert ended(timed) == "not_submitted"

      for choice <- ["approve", "deny"],
          id <- [timed, lost, closed, crashed],
          do: assert(decide(key, id, decision(id, choice)) == {409, "approval_closed"})

      assert entries("approval_decided") == []
      assert calls() == 0
    end

    test "for another plan or step changes nothing", %{key: key} do
      [id, other] = for _ <- 1..2, do: submitted(key, @input)

      for changes <- [
            %{"step_id" => "other"},
            %{"plan_sha256" => String.duplicate("0", 64)},
            %{"plan_sha256" => Repo.get!(Approval, other).plan_sha256}
          ],
          choice <- ["approve", "deny"],
          do: assert(decide(key, id, decision(id, choice, changes)) == {409, "plan_mismatch"})

      assert waits?(id) and waits?(other)
      approve(key, id)
      assert ended(id) == "succeeded"
      assert waits?(other)
      assert calls() == 1
    end

    test "for a plan that the policy no longer allows ends the write", %{key: key} do
      [id, unwanted] = for _ <- 1..2, do: submitted(key, @input)
      policy(["owner"], ["agents"], %{"grants" => []})
      conn = post_decision(key, id, decision(id, "approve"))
      assert %{"code" => "plan_not_allowed"} = error(conn, 409)
      refusal = List.last(entries("refusal"))
      assert %{"policy_reason" => "operation_not_granted", "policy" => %{}} = refusal
      assert ended(id) == "not_submitted"
      assert %{"reason" => "not_permitted"} = own(key, id)

      # Nothing has to be allowed to deny it.
      assert decide(key, unwanted, decision(unwanted, "deny")) == {:ok, "deny"}
      assert [%{"decision" => "deny"}] = entries("approval_decided")
      assert calls() == 0
    end

    test "has exactly three fields", %{key: key} do
      id = submitted(key, @input)
      body = decision(id, "approve")

      for body <- [
            %{},
            Map.delete(body, "step_id"),
            Map.delete(body, "plan_sha256"),
            Map.delete(body, "decision"),
            Map.put(body, "approver", "owner"),
            %{body | "decision" => "Approve"},
            %{body | "decision" => true},
            %{body | "step_id" => 1},
            %{body | "plan_sha256" => nil},
            %{body | "plan_sha256" => "sha256:" <> body["plan_sha256"]},
            [body]
          ],
          do: refused(post_decision(key, id, body), 400, "invalid_decision")

      # A caller who may not decide learns no more from it.
      refused(post_decision(key, id, %{}, as("stranger")), 400, "invalid_decision")
      assert waits?(id)
    end

    test "is not made while the journal, the policy or the reader key is away", %{key: key} do
      id = submitted(key, @input)
      body = decision(id, "approve")

      Repo.query!("""
      CREATE TRIGGER block BEFORE UPDATE ON capability_approvals
      BEGIN SELECT RAISE(ABORT, 'no space'); END
      """)

      error = error(post_decision(key, id, body), 503)
      assert %{"code" => "journal_unavailable", "retryable" => true} = error
      Repo.query!("DROP TRIGGER block")

      # Whoever looks for the cause finds the kind of error, and nothing of the request.
      for {table, line} <- [
            {"capability_approvals", "Decision failed with Exqlite.Error\n"},
            {"policy_installations", "Policy read failed with Exqlite.Error\n"}
          ] do
        Repo.query!("ALTER TABLE #{table} RENAME TO away")

        log =
          capture_log(fn ->
            error = error(post_decision(key, id, body), 503)
            assert %{"code" => "journal_unavailable", "retryable" => true} = error
          end)

        assert log =~ line
        refute log =~ id
        refute log =~ table
        Repo.query!("ALTER TABLE away RENAME TO #{table}")
      end

      # The policy goes away between the two questions of one decision.
      test = self()

      break = fn _, _, %{query: query}, _ ->
        if query =~ "policy_installations" do
          :telemetry.detach("break")
          Repo.query!("ALTER TABLE policy_installations RENAME TO away")
          send(test, :broken)
        end
      end

      :ok = :telemetry.attach("break", [:ex_os, :repo, :query], break, nil)
      on_exit(fn -> :telemetry.detach("break") end)
      error = error(post_decision(key, id, body), 503)
      assert_received :broken
      assert %{"code" => "journal_unavailable", "retryable" => true} = error
      assert waits?(id)

      # So does the seed that says which host the policy is for.
      {:ok, seed} = Keys.current()
      stop_supervised!(Store)
      start_supervised!({Store, mode: :baseline, issuer: "macus"})

      lose = fn _, _, %{query: query}, _ ->
        if query =~ "policy_installations" do
          :telemetry.detach("lose")
          Keys.put({:error, :invalid})
          send(test, :lost)
        end
      end

      # The store learns of it only after the decision.
      :ok = :sys.suspend(Store)
      :ok = :telemetry.attach("lose", [:ex_os, :repo, :query], lose, nil)
      on_exit(fn -> :telemetry.detach("lose") end)

      capture_log(fn ->
        error = error(post_decision(key, id, body), 503)
        assert %{"code" => "journal_unavailable", "retryable" => true} = error
      end)

      assert_received :lost
      :ok = Keys.put(seed)
      :ok = :sys.resume(Store)
      :sys.get_state(Store)
      assert waits?(id)

      :ok = Keys.put(%{seed | reader: nil})
      error = error(post_decision(key, id, body), 503)
      assert %{"code" => "reader_key_unavailable", "retryable" => true} = error
      # Only recording needs the key.
      other = %{body | "plan_sha256" => String.duplicate("0", 64)}
      assert decide(key, id, other) == {409, "plan_mismatch"}
      :ok = Keys.put(seed)

      assert waits?(id)
      assert entries("approval_decided") == []
      approve(key, id)
      assert ended(id) == "succeeded"
    end

    test "is not made after the deadline of its assertion or with a clock behind the journal",
         %{key: key} do
      [id, late] = for _ <- 1..2, do: submitted(key, @input)
      a = Map.put(owner(), :deadline, now() - 1)
      decide = &Executions.decide(%Admission.Admitted{assertion: &1}, &2, decision(&2, "approve"))
      assert decide.(a, id) == {:error, :assertion_expired}

      a = %{a | deadline: now() + 120_000}
      {:ok, _} = Journal.append(%{kind: "clock_sample"}, now: now() + 20_000)
      assert decide.(a, id) == {:error, :clock_unreliable}
      assert waits?(id)

      # The journal has seen a time after the expiry, whatever the clock says now.
      expires = Repo.get!(Approval, late).expires_at
      {:ok, _} = Journal.append(%{kind: "clock_sample"}, now: expires)
      assert {:error, %{code: :approval_closed}} = decide.(a, late)

      assert %Execution{current_state: "not_submitted", reason: "expired"} =
               Repo.get!(Execution, late)

      assert entries("approval_decided") == []
      assert calls() == 0
    end
  end

  describe "a caller who may not decide" do
    test "gets one answer, whatever the case, and only the journal has it", %{key: key} do
      policy(["agent:claude", "owner"], ["agents"])
      id = submitted(key, @input)
      body = decision(id, "approve")
      # `deputy` decides only for another project.
      both = [approver(["deputy"], ["builds"]), approver(["agent:claude", "owner"], ["agents"])]
      policy([], [], %{"approvers" => both})

      # A plan outside the policy, so nobody was asked.
      image = %{remote: "images", fingerprint: String.duplicate("b", 64)}
      GovernedFixture.resolve_with(&{:ok, %{&1 | image: image}})
      %{"execution_id" => never} = json_response(submit(key, body(@input)), 202)
      GovernedFixture.resolve_with(&{:ok, &1})
      host = {"macus", "agent:claude", host_id()}
      plain = %{read_own: true, submit: [{"plain", "1", @input}]}
      Application.put_env(:exos, Executions, %{host => plain})
      conn = submit(key, body(@input, %{"operation_id" => "plain"}))
      %{"execution_id" => core} = json_response(conn, 202)
      Application.delete_env(:exos, Executions)

      # An entry of the host names nobody for a governed write.
      Application.put_env(:exos, Approvals, %{
        {"macus", "stranger", host_id(), "fixture.create", "1"} => [
          %{permissions: @approver, resources: %{"project" => "agents"}}
        ]
      })

      cases = [
        {id, %{"principal" => "agent:claude"}, "requester"},
        {id, %{"principal" => "stranger"}, "approver_not_named"},
        {id, %{"principal" => "deputy"}, "approver_not_named"},
        {id, %{"gateway" => "opsmaru"}, "execution_unknown"},
        {id, %{"target" => "exos-vz-2"}, "execution_unknown"},
        {id, %{"scopes" => ["executions.mutate", "journal.read"]}, "scope_missing"},
        {id, %{"scopes" => []}, "scope_missing"},
        {ExOS.UUIDv7.generate(), %{}, "execution_unknown"},
        {"not-an-id", %{}, "execution_unknown"},
        {core, %{}, "execution_unknown"},
        {never, %{}, "never_requested"}
      ]

      answers =
        for {id, claims, cause} <- cases, choice <- ["approve", "deny"] do
          conn = post_decision(key, id, %{body | "decision" => choice}, claims)
          assert conn.status == 403
          assert %{"refused_because" => ^cause} = List.last(entries("refusal"))
          {conn.resp_body, conn.resp_headers |> List.keydelete("x-request-id", 0) |> Enum.sort()}
        end

      assert [{answer, _}] = Enum.uniq(answers)
      assert %{"error" => %{"code" => "approval_refused"} = error} = Jason.decode!(answer)
      assert error |> Map.keys() |> Enum.sort() == ["code", "message", "retryable"]
      assert waits?(id)
      assert entries("approval_decided") == []
      approve(key, id)
      assert ended(id) == "succeeded"
      assert calls() == 1
    end

    test "cannot relay for another enrollment", %{key: key} do
      id = submitted(key, @input)
      conn = post_decision(key, id, decision(id, "approve"), %{"generation" => 2})
      assert %{"code" => "unsupported_execution_api"} = error(conn, 400)
      assert waits?(id)
    end

    test "is refused before anything else about the request is said", %{key: key} do
      short_term()
      [id, waiting] = for _ <- 1..2, do: submitted(key, @input)
      body = decision(id, "approve")
      wrong = %{body | "plan_sha256" => String.duplicate("0", 64)}
      stranger = as("stranger")
      refused = {403, "approval_refused"}

      assert decide(key, id, wrong, stranger) == refused
      approve(key, id)
      assert ended(id) == "succeeded"

      # Decided: the plan is compared first, and the repeated decision needs its scope.
      assert decide(key, id, body, stranger) == refused
      assert decide(key, id, wrong) == {409, "plan_mismatch"}

      for claims <- [%{"scopes" => []}, %{"gateway" => "opsmaru"}, %{"target" => "exos-vz-2"}],
          do: assert(decide(key, id, body, claims) == refused)

      # The approver who is no longer named may repeat it, and nothing else.
      policy(["deputy"])
      assert decide(key, id, body) == {:ok, "approve"}
      assert decide(key, id, %{body | "decision" => "deny"}) == refused
      assert decide(key, id, wrong) == refused
      assert decide(key, id, body, as("deputy")) == {409, "already_decided"}

      # Expired: the same order, and a decision goes before the expiry.
      expire(waiting)
      body = decision(waiting, "approve")
      wrong = %{body | "plan_sha256" => String.duplicate("0", 64)}
      assert decide(key, waiting, body, stranger) == refused
      assert decide(key, waiting, wrong, as("deputy")) == {409, "plan_mismatch"}
      policy(["deputy"], ["agents"], %{"grants" => []})
      assert decide(key, waiting, body, as("deputy")) == {409, "approval_closed"}
      assert decide(key, id, decision(id, "deny"), as("deputy")) == {409, "already_decided"}
    end

    test "with another plan does not end a write that the policy no longer allows",
         %{key: key} do
      id = submitted(key, @input)
      policy(["owner"], ["agents"], %{"grants" => []})
      wrong = decision(id, "approve", %{"plan_sha256" => String.duplicate("0", 64)})
      assert decide(key, id, wrong) == {409, "plan_mismatch"}
      assert waits?(id)
    end
  end

  test "after a restart of ExOS a first decision is too late, and nothing ran", %{key: key} do
    names = [approver(["deputy", "owner"], ["agents"]), approver(["builder"], ["builds"])]
    provisioned(%{"approvers" => names})
    policy([], [], %{"approvers" => names})
    [id, denied] = for _ <- 1..2, do: submitted(key, @input)
    assert decide(key, denied, decision(denied, "deny"), as("deputy")) == {:ok, "deny"}
    restart()

    for choice <- ["approve", "deny"] do
      assert decide(key, id, decision(id, choice)) == {409, "approval_closed"}
      assert decide(key, denied, decision(denied, choice)) == {409, "already_decided"}

      # Whoever could not decide it before learns nothing now either.
      for who <- ["builder", "stranger"], ended <- [id, denied] do
        refused = {403, "approval_refused"}
        assert decide(key, ended, decision(ended, choice), as(who)) == refused
      end
    end

    assert decide(key, denied, decision(denied, "deny"), as("deputy")) == {:ok, "deny"}
    assert length(entries("approval_decided")) == 1
    assert %{"reason" => "restarted"} = own(key, id)
    assert calls() == 0
  end

  test "a gateway that kept nothing decides with what ExOS gives it", %{key: key} do
    id = submitted(key, @input)
    claims = %{"principal" => "owner", "scopes" => @approver}
    snapshot = json_response(signed(key, "GET", "/executions", nil, claims), 200)
    assert %{"approvals" => [request], "executions" => []} = snapshot
    %{"sequence" => sequence, "execution_id" => ^id} = request
    path = "/journal/#{sequence}/content"
    assert %{"sealed" => _} = json_response(signed(key, "GET", path, nil, claims), 200)
    body = request |> Map.take(["step_id", "plan_sha256"]) |> Map.put("decision", "approve")
    assert decide(key, request["execution_id"], body) == {:ok, "approve"}
    assert ended(id) == "succeeded"

    assert [%{principal: "owner"}] =
             Repo.all(from e in Entry, where: e.kind == "approval_decided")
  end

  describe "the preview" do
    defp with_password(password \\ @password) do
      Registry.withdraw("fixture.create")
      :ok = Registry.register(Secret)

      GovernedFixture.resolve_with(fn plan ->
        hidden = %{key: "environment.DB_PASSWORD", restricted: false}
        {:ok, %{plan | config: [hidden | plan.config]}}
      end)

      Map.put(@input, "password", password)
    end

    test "names a password, and nothing else of ExOS shows it or the provider's digest",
         %{key: key} do
      input = with_password()
      digest = Base.encode16(:crypto.hash(:sha256, @password), case: :lower)
      Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})
      on_exit(fn -> Application.delete_env(:exos, Audit) end)
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: :warning) end)

      {shown, log} =
        with_log([level: :debug], fn ->
          %{"execution_id" => id} = json_response(submit(key, body(input)), 202)
          document = opened(id)

          assert document |> Map.keys() |> Enum.sort() ==
                   ~w(approval_id contract_version effects expires_at gateway operation_id preview principal target)

          assert %{
                   "gateway" => "macus",
                   "principal" => "agent:claude",
                   "operation_id" => "fixture.create",
                   "contract_version" => "1",
                   "effects" => "destructive",
                   "approval_id" => ^id
                 } = document

          assert document["target"] == host_id()
          assert document["expires_at"] == Repo.get!(Approval, id).expires_at
          assert document["preview"]["omitted"]["config"] == ["environment.DB_PASSWORD"]
          assert document["preview"]["name"] == "web"
          decision = post_decision(key, id, decision(id, "approve")).resp_body
          assert ended(id) == "succeeded"
          decided = Entry |> Repo.get_by!(kind: "approval_decided") |> open_content()
          assert Jason.decode!(decided) == document

          feeds =
            for {name, scopes} <- [
                  {"owner", ["journal.read"]},
                  {"owner", @approver},
                  {"agent:claude", ["executions.read"]}
                ],
                path <- ["/activity?after=0", "/executions", "/journal"] do
              claims = %{"principal" => name, "scopes" => scopes}
              signed(key, "GET", path, nil, claims).resp_body
            end

          [Jason.encode!(document), decided, decision | feeds]
        end)

      metadata = Enum.map(Repo.all(Entry), & &1.metadata)
      assert log =~ "capability_approvals"

      for text <- [log | shown ++ metadata], secret <- [@password, digest] do
        refute text =~ secret
        refute text =~ Base.encode64(secret)
      end
    end

    test "is bound with what it hides", %{key: key} do
      first = json_response(submit(key, body(with_password("one"))), 202)["execution_id"]
      second = json_response(submit(key, body(with_password("two"))), 202)["execution_id"]
      assert opened(first)["preview"] == opened(second)["preview"]
      [one, two] = for id <- [first, second], do: Repo.get!(Approval, id).plan_sha256
      assert one != two
      other = decision(second, "approve", %{"plan_sha256" => one})
      assert decide(key, second, other) == {409, "plan_mismatch"}
      approve(key, first)
      assert ended(first) == "succeeded"
      assert waits?(second)
      assert calls() == 1
    end

    test "is part of what was approved", %{key: key} do
      id = submitted(key, @input)

      GovernedFixture.resolve_with(fn plan ->
        {:ok, plan, plan |> GovernedFixture.preview(@input) |> Map.put("description", "other")}
      end)

      approve(key, id)
      assert ended(id) == "not_submitted"
      assert %{"reason" => "not_permitted"} = own(key, id)
      assert calls() == 0
    end

    test "has to show every restricted setting, or nobody is asked", %{key: key} do
      raw = %{key: "raw.lxc", restricted: true}
      disk = %{type: "disk", host_path: "/srv", restricted: true}
      policy(["owner"], ["agents"], %{"grants" => [grant(%{"approval" => "always"})]})

      with_raw = fn plan -> {:ok, %{plan | config: [raw | plan.config]}} end

      device = fn change ->
        fn plan ->
          plan = %{plan | devices: [disk]}
          {:ok, plan, change.(GovernedFixture.preview(plan, @input))}
        end
      end

      allow_disk()

      for resolve <- [
            with_raw,
            fn plan ->
              {:ok, plan} = with_raw.(plan)
              # Marked or not, the plan says that it is restricted.
              preview = put_in(GovernedFixture.preview(plan, @input)["restricted"]["config"], [])
              {:ok, plan, preview}
            end,
            device.(&put_in(&1["omitted"]["devices"], %{"disk0" => ["source"]})),
            device.(&put_in(&1["restricted"]["devices"], [])),
            device.(&put_in(&1["restricted"]["devices"], ["disk1"])),
            device.(&put_in(&1["restricted"]["devices"], ["disk0", "disk0", "x"])),
            device.(&Map.delete(&1, "restricted")),
            device.(&Map.delete(&1, "omitted"))
          ] do
        GovernedFixture.resolve_with(resolve)
        receipt = json_response(submit(key, body(@input)), 202)
        assert %{"stage" => "not_submitted", "reason" => "not_permitted"} = receipt
        denied = List.last(entries("capability_denied"))
        assert denied["policy_reason"] == "restricted_setting_hidden"
        refute inspect(denied) =~ "raw.lxc"
      end

      assert Repo.aggregate(Approval, :count) == 0

      # A restricted setting that the preview shows is what an approval is for.
      GovernedFixture.resolve_with(device.(& &1))
      id = submitted(key, @input)
      assert opened(id)["preview"]["restricted"]["devices"] == ["disk0"]
      approve(key, id)
      assert ended(id) == "succeeded"
    end

    # Both documents allow the host path, so only the preview decides.
    defp allow_disk do
      wide = grant(%{"approval" => "always", "host_paths" => ["/srv"]})
      provisioned(%{"grants" => [wide], "approvers" => [approver(["owner"], ["agents"])]})
      policy(["owner"], ["agents"], %{"grants" => [wide]})
    end

    test "is needed from the provider, for the project of the input", %{key: key} do
      for {answer, reason, cause} <- [
            {&{:without_preview, &1}, "plan_refused", "preview_missing"},
            {&{:ok, &1, nil}, "provider_unavailable", "plan_unavailable"},
            {&{:ok, &1, "text"}, "provider_unavailable", "plan_unavailable"},
            {&{:ok, &1, %{"pid" => self()}}, "provider_unavailable", "plan_unavailable"},
            {&{:ok, %{&1 | namespace: "builds"}}, "provider_unavailable", "plan_unavailable"},
            {&{:ok, %{&1 | namespace: nil}}, "provider_unavailable", "plan_unavailable"}
          ] do
        GovernedFixture.resolve_with(answer)
        receipt = json_response(submit(key, body(@input)), 202)
        assert %{"stage" => "not_submitted", "reason" => ^reason} = receipt
        assert %{"policy_reason" => ^cause} = List.last(entries("capability_denied"))
      end

      assert Repo.aggregate(Approval, :count) == 0
      assert calls() == 0
    end
  end

  describe "an approver whom only the policy names" do
    setup do
      grants = [approver(["owner"], ["agents"]), approver(["deputy"], ["builds"])]
      policy([], [], %{"approvers" => grants})
      :ok
    end

    test "sees, opens and decides the requests of their projects and nothing else",
         %{key: key} do
      assert Application.fetch_env(:exos, Approvals) == :error
      mine = submitted(key, @input)
      other = submitted(key, %{@input | "project" => "builds"})
      claims = %{"principal" => "owner", "scopes" => @approver}

      assert [{"approval", %{"execution_id" => ^mine, "status" => "pending"} = event}] =
               feed(key, "owner", @approver)

      refute is_map_key(event, "stage")

      snapshot = json_response(signed(key, "GET", "/executions", nil, claims), 200)
      assert [%{"execution_id" => ^mine}] = snapshot["approvals"]
      assert snapshot["executions"] == []

      %{"entries" => [entry]} = json_response(signed(key, "GET", "/journal", nil, claims), 200)
      assert entry["sequence"] == Repo.get!(Approval, mine).request_sequence
      assert {"agents", entry} = Map.pop!(entry, "namespace")
      refute inspect(entry) =~ "agents"

      assert %{"sealed" => _} = json_response(preview(key, mine, claims), 200)
      assert json_response(preview(key, other, claims), 404)
      assert json_response(preview(key, mine, %{claims | "principal" => "deputy"}), 404)
      assert json_response(preview(key, mine, %{claims | "scopes" => ["executions.read"]}), 403)

      # No other content of the same execution opens.
      for %{kind: kind, sequence: sequence} <- Repo.all(from e in Entry, order_by: e.sequence),
          kind != "approval_requested",
          do:
            assert(signed(key, "GET", "/journal/#{sequence}/content", nil, claims).status == 404)

      assert decide(key, other, decision(other, "approve")) == {403, "approval_refused"}
      approve(key, mine)
      assert ended(mine) == "succeeded"

      # Decided, so there is nothing left to see.
      assert feed(key, "owner", @approver) == []
      assert json_response(preview(key, mine, claims), 404)
    end

    test "sees nothing of a request that they made, or that came through another gateway",
         %{key: key} do
      policy(["agent:claude", "owner"], ["agents"])
      id = submitted(key, @input)
      assert feed(key, "agent:claude", @approver) == []
      claims = %{"principal" => "agent:claude", "scopes" => @approver}
      assert json_response(preview(key, id, claims), 404)
      claims = %{"principal" => "owner", "scopes" => @approver, "gateway" => "opsmaru"}
      assert json_response(preview(key, id, claims), 404)
      page = json_response(signed(key, "GET", "/activity?after=0", nil, claims), 200)
      assert page["events"] == []
    end

    test "sees and decides nothing from before another installation of the policy", %{key: key} do
      id = submitted(key, @input)
      stop_supervised!(Store)
      GovernedFixture.allow_writes(["agents"])
      start_supervised!({Store, mode: :standalone, issuer: "operator", target: host_id()})
      bytes = GovernedFixture.document("standalone", %{"issuer" => "operator"})
      {:ok, :activated} = Store.activate(bytes)
      assert feed(key, "owner", @approver) == []
      claims = %{"principal" => "owner", "scopes" => @approver}
      assert json_response(preview(key, id, claims), 404)
      assert decide(key, id, decision(id, "approve")) == {403, "approval_refused"}
      assert waits?(id)
      # The same person decides what was asked since.
      later = submitted(key, @input)
      assert [{"approval", %{"execution_id" => ^later}}] = feed(key, "owner", @approver)
      approve(key, later)
      assert ended(later) == "succeeded"
    end

    test "sees a withdrawn operation no more", %{key: key} do
      id = submitted(key, @input)
      Registry.withdraw("fixture.create")
      assert feed(key, "owner", @approver) == []
      claims = %{"principal" => "owner", "scopes" => @approver}
      assert json_response(preview(key, id, claims), 404)
    end

    test "loses the request with the policy, also while subscribed", %{key: key} do
      topic = "activity:" <> host_id()
      headers = [{"upgrade", "websocket"}]
      uri = "/socket/websocket?vsn=2.0.0"

      upgrade =
        claims(%{
          "principal" => "owner",
          "host" => "macus.internal",
          "path" => uri,
          "headers_sha256" => Headers.sha256(headers)
        })

      {:ok, admitted} = Admission.admit(signed_request(upgrade, key, headers))
      socket = socket(GatewaySocket, nil, %{upgrade: admitted.assertion})

      claims =
        claims(%{
          "method" => "JOIN",
          "host" => "macus.internal",
          "path" => "/#{topic}?after=0",
          "api_version" => "1",
          "principal" => "owner",
          "scopes" => @approver
        })

      payload = %{"assertion" => Assertion.sign(claims, key), "after" => 0}
      assert {:ok, _, joined} = join(socket, topic, payload)
      first = submitted(key, @input)
      assert_push "approval", %{execution_id: ^first, status: "pending"}, 2_000

      # Another approver in both documents keeps the requests coming for them.
      both = [approver(["deputy"], ["agents"]), approver(["owner"], ["builds"])]
      policy([], [], %{"approvers" => both})
      submitted(key, @input)
      refute_push "approval", %{status: "pending"}, 600
      builds = submitted(key, %{@input | "project" => "builds"})
      assert_push "approval", %{execution_id: ^builds}, 2_000

      monitor = Process.monitor(joined.channel_pid)
      Process.unlink(joined.channel_pid)
      policy(["deputy"], ["agents", "builds"])
      assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000

      claims = %{"principal" => "owner", "scopes" => @approver}
      assert json_response(preview(key, first, claims), 403)
      assert decide(key, first, decision(first, "approve")) == {403, "approval_refused"}
      assert waits?(first)
      assert decide(key, first, decision(first, "deny"), as("deputy")) == {:ok, "deny"}
    end

    test "has other read grants after every change of the policy" do
      {:ok, before} = Visibility.new(owner())
      {:ok, same} = Visibility.new(owner())
      assert Visibility.rights(before) == Visibility.rights(same)
      # Nothing about this approver changes.
      grants = [approver(["owner"], ["agents"]), approver(["deputy"], ["agents", "builds"])]
      policy([], [], %{"approvers" => grants})
      {:ok, later} = Visibility.new(owner())
      refute Visibility.rights(before) == Visibility.rights(later)
    end
  end

  test "one request gives each of its three readers one event", %{key: key} do
    Application.put_env(:exos, Audit, %{{"macus", "reader", host_id()} => ["journal.read"]})
    on_exit(fn -> Application.delete_env(:exos, Audit) end)
    id = submitted(key, @input)
    %{request_sequence: sequence, plan_sha256: plan} = Repo.get!(Approval, id)
    at = fn events -> for {name, %{"sequence" => ^sequence} = e} <- events, do: {name, e} end

    assert [{"execution", own}] = at.(feed(key, "agent:claude", ["executions.read"]))
    assert %{"stage" => "awaiting_approval", "execution_id" => ^id} = own
    assert map_size(own) == 3
    assert [{"approval", asked}] = at.(feed(key, "owner", @approver))
    assert asked["plan_sha256"] == plan
    refute is_map_key(asked, "stage")
    assert [{"approval", seen}] = at.(feed(key, "reader", ["journal.read"]))
    assert seen == Map.put(asked, "stage", "awaiting_approval")
  end

  test "a write that nobody can approve ends at once, and only the operator learns why",
       %{key: key} do
    Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})
    on_exit(fn -> Application.delete_env(:exos, Audit) end)

    alone = fn names ->
      provisioned(%{"approvers" => [approver(names, ["agents"])]})
    end

    for change <- [
          fn -> policy([]) end,
          fn -> policy(["agent:claude"]) end,
          fn -> policy(["owner"], ["builds"]) end,
          # Only one of the two documents names anybody. The owner's cannot be wider.
          fn ->
            alone.(["agent:claude", "owner"])
            policy([])
          end
        ] do
      change.()
      started = now()
      receipt = json_response(submit(key, body(@input)), 202)
      assert %{"stage" => "not_submitted", "reason" => "not_permitted"} = receipt
      assert now() - started < 5_000
      id = receipt["execution_id"]
      assert [%{"stage" => "not_submitted", "reason" => "not_permitted"}] = receipt["steps"]

      agent = %{"principal" => "agent:claude", "scopes" => @submit ++ ["journal.read"]}
      owner = %{"principal" => "owner", "scopes" => ["journal.read"]}
      journal = fn claims -> signed(key, "GET", "/journal?after=0", nil, claims).resp_body end
      read = fn claims -> all_entries(key, claims) end

      # The operator finds the cause under the ID of the execution.
      assert [%{"metadata" => %{"correlation_id" => ^id} = cause}] =
               Enum.filter(read.(owner), fn e ->
                 e["kind"] == "capability_denied" and e["metadata"]["correlation_id"] == id
               end)

      assert %{"policy_reason" => "no_approver", "policy" => %{}} = cause
      refute is_map_key(cause, "execution_id")

      texts = [
        journal.(agent),
        Jason.encode!(read.(agent)),
        Jason.encode!(own(key, id)),
        inspect(feed(key, "agent:claude", ["executions.read"]), limit: :infinity)
      ]

      assert Jason.encode!(read.(agent)) =~ id
      for text <- texts, do: refute(text =~ "no_approver" or text =~ "approver")
    end

    assert Repo.aggregate(Approval, :count) == 0
    assert entries("approval_requested") == []
    assert calls() == 0
    assert waiting() == []
    assert {:ok, _} = Journal.verify_chain()
  end

  defp all_entries(key, claims, cursor \\ 0) do
    path = "/journal?after=#{cursor}"
    page = json_response(signed(key, "GET", path, nil, claims), 200)

    if page["more"],
      do: page["entries"] ++ all_entries(key, claims, page["after"]),
      else: page["entries"]
  end
end
