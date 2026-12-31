defmodule ExOS.Web.GovernedWriteTest do
  @moduledoc """
  A governed write from the signed submission to its end, with a scripted provider.
  `{:planned, _}` and `{:called, _, _}` count every contact with it.
  """
  use ExOS.GovernedWriteCase

  alias ExOS.{
    Capability,
    Dispatcher,
    Executions,
    GovernedFixture,
    PolicyFixtures,
    Repo
  }

  alias ExOS.Capability.{Approval, Approvals, Audit, Budget, Governance, Registry}
  alias ExOS.Executions.{Execution, Pending}
  alias ExOS.Journal.{Entry, Replay, Writer}
  alias ExOS.Normals.Reservations
  alias ExOS.Policy.Store

  defmodule CoreWrite do
    @moduledoc false
    def descriptor,
      do: GovernedFixture.Write.descriptor() |> Map.drop([:governed, :max_input_bytes])

    defdelegate execute(context, input), to: GovernedFixture
  end

  defmodule LostReply do
    @moduledoc false
    defdelegate descriptor, to: GovernedFixture.Write
    defdelegate plan(context, input), to: GovernedFixture

    def execute(context, input) do
      GovernedFixture.execute(context, input)
      exit(:connection_lost)
    end
  end

  # What the operation of a provider would be if core could register it.
  defmodule Create do
    @moduledoc false
    def descriptor,
      do: %{GovernedFixture.Write.descriptor() | operation_id: "incus_instance_create"}

    defdelegate plan(context, input), to: GovernedFixture
    defdelegate execute(context, input), to: GovernedFixture
  end

  @submit ~w(executions.mutate executions.read executions.submit incus.write)
  @input %{"project" => "agents", "name" => "private-name"}

  defp nothing_happened do
    assert Repo.aggregate(Execution, :count) == 0
    assert Repo.aggregate(Approval, :count) == 0
    assert waiting() == []
    refute_received {:planned, _}
    refute_received {:called, _, _}
  end

  defp not_run(key, id, reason) do
    assert ended(id) == "not_submitted"
    refute_received {:called, _, _}
    assert entries("capability_intent") == []
    assert %{"stage" => "not_submitted", "reason" => ^reason} = shown = status(key, id)
    refute is_map_key(shown, "error")
    assert {:ok, _} = Replay.verify()
  end

  # Runs `change` in the journal writer once the intent is recorded, before the writer
  # answers.
  defp after_intent(change) do
    :ok =
      :telemetry.attach(
        "after-intent",
        [:ex_os, :repo, :query],
        fn _, _, %{query: query}, _ ->
          cond do
            query =~ ~s(UPDATE "executions") ->
              Process.put(:intent, true)

            query == "commit" and Process.delete(:intent) ->
              # The outcome updates the execution too. Only hold the intent.
              :telemetry.detach("after-intent")
              change.()

            true ->
              :ok
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach("after-intent") end)
  end

  defp filled do
    receive do
      {:filled, pid} -> [pid | filled()]
    after
      0 -> []
    end
  end

  describe "an agent that the policy allows" do
    test "reads its own writes without an entry of the host", %{key: key} do
      id = submitted(key)
      claims = %{"principal" => "agent:claude", "scopes" => ["executions.read"]}
      path = "/executions/" <> id
      assert Application.fetch_env(:exos, Executions) == :error
      shown = json_response(signed(key, "GET", path, nil, claims), 200)
      assert %{"stage" => "awaiting_approval"} = shown
      grants(%{"grants" => []})
      assert json_response(signed(key, "GET", path, nil, claims), 200) == shown
      unsigned = %{claims | "scopes" => ["executions.submit"]}
      assert json_response(signed(key, "GET", path, nil, unsigned), 403)
      other = %{claims | "principal" => "agent:pi"}
      assert json_response(signed(key, "GET", path, nil, other), 403)
    end

    test "chooses names the host has never seen, and each write waits for its own approval",
         %{key: key} do
      inputs = for name <- ["private-one", "private-two"], do: %{@input | "name" => name}

      [first, second] =
        for input <- inputs do
          conn = submit(key, body(input))

          assert %{"stage" => "awaiting_approval", "execution_id" => id} =
                   json_response(conn, 202)

          assert get_resp_header(conn, "location") == ["/executions/" <> id]
          assert_received {:planned, ^input}
          id
        end

      refute inspect(Application.get_all_env(:exos)) =~ "private-one"

      assert [%{"approval_id" => ^first} = one, %{"approval_id" => ^second} = two] =
               entries("approval_requested")

      assert one["plan_sha256"] != two["plan_sha256"]
      refute_received {:called, _, _}

      # One decision counts for one write.
      approve(key, second)
      assert ended(second) == "succeeded"
      input = List.last(inputs)
      assert_received {:called, %{principal: "agent:claude", correlation_id: ^second}, ^input}
      assert Repo.get!(Execution, first).current_state == "awaiting_approval"
      approve(key, first)
      assert ended(first) == "succeeded"
      assert_received {:called, %{correlation_id: ^first}, _}
      refute_received {:called, _, _}
    end

    test "a governed module write does not reserve provider capacity", %{key: key} do
      {:ok, before} = Reservations.watermark()
      id = submitted(key)
      approve(key, id)
      assert ended(id) == "succeeded"

      assert {:ok, %{"agents" => %{"instances" => 0}}} =
               Writer.run(fn ->
                 Reservations.totals(before, host_id(), ["agents"], :providers)
               end)
    end

    test "leaves its plan and policy in the journal, and names only sealed", %{key: key} do
      id = submitted(key)
      approve(key, id)
      assert ended(id) == "succeeded"
      {:ok, policy} = Store.current()
      %{"policy" => identity} = ExOS.Policy.evidence(policy)
      %{plan_sha256: digest} = Repo.get!(Approval, id)

      for kind <- ~w(approval_requested approval_decided capability_intent) do
        assert [%{"policy" => ^identity, "plan_sha256" => ^digest, "correlation_id" => ^id}] =
                 entries(kind)
      end

      assert [%{"policy" => ^identity, "execution_id" => ^id, "code" => "ok"}] =
               entries("capability_outcome")

      for kind <- ["approval_requested", "capability_intent"] do
        assert %{principal: "agent:claude", target: "exos-vz-1"} = Repo.get_by!(Entry, kind: kind)
      end

      assert %{principal: "owner"} = Repo.get_by!(Entry, kind: "approval_decided")
      for e <- Repo.all(Entry), do: refute(e.metadata =~ "private-name" or e.metadata =~ "done")
      preview = Repo.get_by!(Entry, kind: "approval_requested") |> open_content()
      assert preview =~ "private-name" and not (preview =~ "plan_digest")
      assert Repo.get_by!(Entry, kind: "capability_outcome") |> open_content() =~ "done"

      # The operator finds all of it under one ID.
      Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})
      on_exit(fn -> Application.delete_env(:exos, Audit) end)

      operator = %{
        gateway: "macus",
        principal: "owner",
        target: host_id(),
        scopes: ["journal.read"]
      }

      {:ok, found} = Audit.lookup(operator, id)

      assert Enum.map(found, & &1.kind) ==
               ~w(approval_requested approval_decided capability_intent capability_outcome)

      assert {:ok, _} = Replay.rebuild()
    end

    test "gets one execution for repeated and concurrent deliveries", %{key: key} do
      body = body(@input)
      tasks = for _ <- 1..5, do: Task.async(fn -> json_response(submit(key, body), 202) end)
      assert [id] = tasks |> Task.await_many() |> Enum.map(& &1["execution_id"]) |> Enum.uniq()
      assert_received {:planned, _}
      refute_received {:planned, _}
      changed = put_in(body, ["steps", Access.at(0), "input", "name"], "other")
      refused(submit(key, changed), 409, "dispatch_conflict")
      refused(submit(key, body, %{"principal" => "agent:pi"}), 409, "dispatch_conflict")

      approve(key, id)
      assert ended(id) == "succeeded"
      assert %{"stage" => "succeeded"} = json_response(submit(key, body), 202)
      assert_received {:called, _, _}
      refute_received {:called, _, _}
    end

    test "loses nothing when its gateway disconnects", %{key: key} do
      test = self()

      GovernedFixture.resolve_with(fn plan ->
        send(test, {:resolving, self()})
        receive do: (:go -> {:ok, plan})
      end)

      {gateway, ref} = spawn_monitor(fn -> submit(key, body(@input)) end)
      assert_receive {:resolving, provider}, 2_000
      Process.exit(gateway, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      GovernedFixture.resolve_with(&{:ok, &1})
      send(provider, :go)
      [pid] = waiting()
      # Answers once it has asked for the approval.
      :sys.get_state(pid)
      %{id: id} = Repo.one!(Execution)
      approve(key, id)
      assert ended(id) == "succeeded"
      assert_received {:called, _, _}
    end
  end

  describe "before anything is recorded" do
    test "every missing permission gives the same answer", %{key: key} do
      plain = refused(submit(key, body(@input), %{"scopes" => []}), 403, "execution_forbidden")

      for scope <- @submit do
        conn = submit(key, body(@input), %{"scopes" => @submit -- [scope]})
        assert refused(conn, 403, "execution_forbidden") == plain
      end

      other = submit(key, body(@input), %{"principal" => "agent:pi"})
      assert refused(other, 403, "execution_forbidden") == plain

      # The exact input and a dispatch ID in the host configuration change nothing.
      Application.put_env(:exos, Executions, %{
        {"macus", "agent:claude", host_id()} => %{
          read_own: true,
          submit: [{"fixture.create", "1", @input}],
          approved: %{"listed" => ExOS.UUIDv7.generate()}
        }
      })

      for overrides <- [
            %{"grants" => []},
            %{"grants" => [GovernedFixture.grant(%{"operations" => ["fixture.inspect"]})]},
            %{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds"]})]}
          ] do
        grants(overrides)
        conn = submit(key, body(@input, %{}, "listed" <> assertion_id()))
        assert refused(conn, 403, "execution_forbidden") == plain
      end

      stop_supervised!(Store)
      assert refused(submit(key, body(@input)), 403, "execution_forbidden") == plain
      nothing_happened()
    end

    test "a project of the baseline needs no entry of the host", %{key: key} do
      assert Application.fetch_env(:exos, Governance) == :error
      id = submitted(key)
      approve(key, id)
      assert ended(id) == "succeeded"
      assert_received {:called, _, @input}
      assert {:ok, _} = Replay.verify()
    end

    test "an entry of the host opens and closes nothing in baseline mode", %{key: key} do
      both = GovernedFixture.grant(%{"namespaces" => ["agents", "builds"]})
      builds = body(%{@input | "project" => "builds"})

      # The entry and the owner name the project, and the baseline does not have it.
      GovernedFixture.allow_writes(["builds"])
      grants(%{"grants" => [both]})
      baseline(%{"grants" => [GovernedFixture.grant()]})
      refused(submit(key, builds), 403, "execution_forbidden")

      # Another operation is no create, and another target is another host.
      for change <- [
            %{"operations" => ["fixture.inspect"]},
            %{"targets" => ["exos-vz-2"], "operations" => ["fixture.create"]}
          ] do
        more = Map.merge(both, Map.merge(change, %{"id" => "more", "namespaces" => ["builds"]}))
        baseline(%{"grants" => [GovernedFixture.grant(), more]})
        refused(submit(key, builds), 403, "execution_forbidden")
      end

      nothing_happened()

      # Now the baseline has it, and the entry names neither of the two.
      GovernedFixture.allow_writes([])
      baseline()
      submitted(key)
      submitted(key, %{@input | "project" => "builds"})
    end

    test "a policy without its baseline opens nothing", %{key: key} do
      stop_supervised!(Store)
      GovernedFixture.allow_writes(["agents"])
      start_supervised!({Store, mode: :baseline, issuer: "other", target: host_id()})
      assert Store.current() == {:error, :policy_incomplete}
      refused(submit(key, body(@input)), 403, "execution_forbidden")
      nothing_happened()
    end

    for mode <- [:standalone, :enrolled] do
      @tag mode: mode
      test "every wrong entry of the host gives that answer in the mode #{mode}", %{key: key} do
        plain = refused(submit(key, body(@input), %{"scopes" => []}), 403, "execution_forbidden")
        entry = {"macus", host_id(), "fixture.create", "1"}

        for entries <- [
              nil,
              %{},
              %{entry => []},
              %{entry => ["builds"]},
              %{entry => ["agents*"]},
              %{put_elem(entry, 0, "opsmaru") => ["agents"]},
              %{put_elem(entry, 1, "elsewhere") => ["agents"]},
              %{put_elem(entry, 2, "fixture.delete") => ["agents"]},
              %{put_elem(entry, 3, "2") => ["agents"]}
            ] do
          if entries,
            do: Application.put_env(:exos, Governance, entries),
            else: Application.delete_env(:exos, Governance)

          assert refused(submit(key, body(@input)), 403, "execution_forbidden") == plain
        end

        # An entry for a create that the policy does not list.
        GovernedFixture.allow_writes(["agents"])
        grants(%{"grants" => [GovernedFixture.grant(%{"operations" => ["fixture.inspect"]})]})
        assert refused(submit(key, body(@input)), 403, "execution_forbidden") == plain
        nothing_happened()
      end

      @tag mode: mode
      test "a project that only the policy has is refused in the mode #{mode}", %{key: key} do
        grants(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["agents", "builds"]})]})
        refused(submit(key, body(%{@input | "project" => "builds"})), 403, "execution_forbidden")
        error = refused(submit(key, body(Map.delete(@input, "project"))), 400, "project_required")
        assert error["projects"] == ["agents"]
        nothing_happened()

        GovernedFixture.allow_writes(["agents", "builds"])
        id = submitted(key)
        approve(key, id)
        assert ended(id) == "succeeded"
      end
    end

    test "an input that does not fit the contract or its size limit is refused", %{key: key} do
      # Each value fits its own limit, and together they are over the contract's.
      long = %{
        @input
        | "name" => String.duplicate("é", 32),
          "project" => String.duplicate("a", 32)
      }

      open = GovernedFixture.grant(%{"namespaces" => ["agents", long["project"]]})
      baseline(%{"grants" => [open]})
      grants(%{"grants" => [open]})

      for input <- [
            %{},
            Map.put(@input, "extra", "x"),
            Map.delete(@input, "name"),
            %{@input | "name" => 1},
            %{@input | "name" => nil},
            %{@input | "project" => 1},
            %{@input | "project" => nil},
            %{@input | "name" => String.duplicate("a", 33)},
            Map.put(@input, "approval_id", ExOS.UUIDv7.generate()),
            Map.delete(@input, "project") |> Map.put("extra", "x"),
            long
          ] do
        error = refused(submit(key, body(input)), 400, "invalid_input")
        assert Map.keys(error) == ["code", "message", "retryable"]
      end

      refused(submit(key, body(@input, %{"contract_version" => "2"})), 403, "execution_forbidden")
      refused(submit(key, Map.delete(body(@input), "nonce")), 400, "invalid_submission")
      # A caller without permission does not learn whether the input fits.
      refused(submit(key, body(%{}), %{"principal" => "agent:pi"}), 403, "execution_forbidden")
      nothing_happened()
    end

    test "a write without a project gets the names it can choose from", %{key: key} do
      grants(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds", "agents"]})]})
      unnamed = Map.delete(@input, "project")
      conn = submit(key, body(unnamed))

      assert json_response(conn, 400) == %{
               "error" => %{
                 "code" => "project_required",
                 "message" => "name one of the projects",
                 "retryable" => false,
                 "projects" => ["agents", "builds"],
                 "more" => false
               }
             }

      # The journal keeps the code and not the names.
      assert %{"code" => "project_required"} = refusal = List.last(entries("refusal"))
      refute inspect(refusal) =~ "agents"

      # A project of another caller, or of this one for another operation, stays out.
      base = GovernedFixture.grant(%{"namespaces" => ["builds", "agents"]})

      other =
        Map.merge(base, %{"id" => "o", "principals" => ["agent:pi"], "namespaces" => ["p10"]})

      read = Map.merge(base, %{"id" => "r", "operations" => ["fixture.inspect"]})
      read = Map.put(read, "namespaces", ["p11"])
      grants(%{"grants" => [base, other, read]})
      error = refused(submit(key, body(unnamed)), 400, "project_required")
      assert error["projects"] == ["agents", "builds"]

      refused(submit(key, body(unnamed), %{"principal" => "agent:x"}), 403, "execution_forbidden")

      # Only what both documents have, and the entry of the host is not asked.
      GovernedFixture.allow_writes(["builds"])
      baseline(%{"grants" => [%{base | "namespaces" => ["agents", "p12"]}]})
      grants(%{"grants" => [%{base | "namespaces" => ["agents"]}]})
      error = refused(submit(key, body(unnamed)), 400, "project_required")
      assert error["projects"] == ["agents"]
      baseline(%{"grants" => [%{base | "namespaces" => ["p42"]}]})
      refused(submit(key, body(unnamed)), 403, "execution_forbidden")
      nothing_happened()
    end

    test "at most 32 names are given, in ascending order", %{key: key} do
      names = for n <- 10..42, do: "p#{n}"
      unnamed = Map.delete(@input, "project")

      for {count, more} <- [{33, true}, {32, false}] do
        some = names |> Enum.take(count) |> Enum.shuffle()
        grants(%{"grants" => [GovernedFixture.grant(%{"namespaces" => some})]})
        error = refused(submit(key, body(unnamed)), 400, "project_required")
        assert error["projects"] == Enum.take(names, 32) and error["more"] == more
      end

      nothing_happened()
    end
  end

  describe "a recorded write ends as not_submitted" do
    test "without asking anybody if its plan is outside the policy", %{key: key} do
      image = %{remote: "images", fingerprint: String.duplicate("b", 64)}
      GovernedFixture.resolve_with(&{:ok, %{&1 | image: image}})

      assert %{"stage" => "not_submitted", "execution_id" => id} =
               receipt = json_response(submit(key, body(@input)), 202)

      # The agent learns no cause here. The operator finds it in the journal.
      assert receipt["reason"] == "not_permitted"
      assert Repo.aggregate(Approval, :count) == 0
      not_run(key, id, "not_permitted")

      assert [%{"correlation_id" => ^id, "policy_reason" => "not_granted"} = denial] =
               entries("capability_denied")

      {:ok, current} = Store.current()
      %{"policy" => expected} = ExOS.Policy.evidence(current)
      assert %{"policy" => ^expected, "policy_layer" => "baseline"} = denial
      assert [%{"execution_id" => ^id}] = entries("execution_not_submitted")
    end

    test "if the provider has no plan for it", %{key: key} do
      for {answer, reason, cause} <- [
            {fn _ -> {:error, :unavailable} end, "provider_unavailable", "plan_unavailable"},
            {fn _ -> exit(:connection_lost) end, "provider_unavailable", "plan_unavailable"},
            {fn _ -> raise "private-name" end, "provider_unavailable", "plan_unavailable"},
            {fn _ -> :other end, "provider_unavailable", "plan_unavailable"},
            {&{:ok, Map.delete(&1, :image)}, "provider_unavailable", "plan_unavailable"},
            {fn _ -> {:error, :not_found} end, "plan_refused", "plan_refused"}
          ] do
        GovernedFixture.resolve_with(answer)
        receipt = json_response(submit(key, body(@input)), 202)
        assert %{"stage" => "not_submitted", "reason" => ^reason} = receipt
        assert %{"policy_reason" => ^cause} = List.last(entries("capability_denied"))
        assert Repo.aggregate(Approval, :count) == 0
        not_run(key, receipt["execution_id"], reason)
      end
    end

    test "if the provider does not answer in time", %{key: key} do
      previous = Application.fetch_env(:exos, Budget)
      limits = %{max_concurrent: 8, per_principal: 2, timeout_ms: 100, max_output_bytes: 65_536}
      Application.put_env(:exos, Budget, limits)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:exos, Budget, value)
          :error -> Application.delete_env(:exos, Budget)
        end
      end)

      GovernedFixture.resolve_with(fn _ -> Process.sleep(:infinity) end)
      receipt = json_response(submit(key, body(@input)), 202)
      not_run(key, receipt["execution_id"], "provider_unavailable")
    end

    test "if a permission goes away between the approval and the admission", %{key: key} do
      withdraw = [
        fn -> baseline(%{"grants" => []}) end,
        fn -> baseline(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds"]})]}) end,
        fn -> grants(%{"grants" => []}) end,
        fn -> grants(%{"approvers" => []}) end
      ]

      for change <- withdraw do
        id = submitted(key)

        # The provider resolves the plan again after the decision and before admission.
        GovernedFixture.resolve_with(fn plan ->
          change.()
          {:ok, plan}
        end)

        approve(key, id)
        not_run(key, id, "not_permitted")
        assert_received {:planned, _}
        assert Repo.get!(Approval, id).intent_sequence == nil
        GovernedFixture.resolve_with(&{:ok, &1})
        baseline()
        grants()
      end
    end

    test "if the baseline closes the project after approval but before dispatch", %{key: key} do
      id = submitted(key)
      record_approval(id)
      baseline(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds"]})]})
      {:ok, policy} = Store.current()
      %{"policy" => closed} = ExOS.Policy.evidence(policy)

      approve(key, id)
      not_run(key, id, "not_permitted")
      refute_received {:planned, _}

      assert [
               %{
                 "correlation_id" => ^id,
                 "policy" => ^closed,
                 "policy_layer" => "baseline",
                 "policy_reason" => "not_granted"
               }
             ] = entries("capability_denied")
    end

    test "if its project is closed before the admission, and the journal says by what", ctx do
      %{key: key} = ctx
      id = submitted(key)
      GovernedFixture.allow_writes(["agents"])
      baseline(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds"]})]})

      # The approval ends the write in the same transaction, so no later answer counts.
      assert decide(key, id, decision(id, "approve")) == {409, "plan_not_allowed"}
      not_run(key, id, "not_permitted")

      for again <- ["approve", "deny"],
          do: assert(decide(key, id, decision(id, again)) == {409, "approval_closed"})

      assert entries("approval_decided") == []
      not_run(key, id, "not_permitted")
      assert Enum.count(entries("execution_not_submitted"), &(&1["execution_id"] == id)) == 1

      baseline()
      id = submitted(key)

      GovernedFixture.resolve_with(fn plan ->
        baseline(%{"grants" => [GovernedFixture.grant(%{"namespaces" => ["builds"]})]})
        {:ok, plan}
      end)

      approve(key, id)
      not_run(key, id, "not_permitted")
      {:ok, policy} = Store.current()
      %{"policy" => closed} = ExOS.Policy.evidence(policy)
      denied = List.last(entries("capability_denied"))

      assert %{
               "policy" => ^closed,
               "policy_layer" => "baseline",
               "policy_reason" => "not_granted"
             } =
               denied
    end

    for mode <- [:standalone, :enrolled] do
      @tag mode: mode
      test "if the host entry goes away in the mode #{mode}", %{key: key} do
        # The host entry is not the approver's concern. The check for admission finds it.
        id = submitted(key)
        Application.delete_env(:exos, Governance)
        approve(key, id)
        not_run(key, id, "not_permitted")

        for change <- [
              fn -> Application.delete_env(:exos, Governance) end,
              fn -> GovernedFixture.allow_writes(["builds"]) end
            ] do
          GovernedFixture.allow_writes(["agents"])
          id = submitted(key)

          GovernedFixture.resolve_with(fn plan ->
            change.()
            {:ok, plan}
          end)

          approve(key, id)
          not_run(key, id, "not_permitted")
          assert_received {:planned, _}
          GovernedFixture.resolve_with(&{:ok, &1})
        end

        # Between the admission and the call.
        GovernedFixture.allow_writes(["agents"])
        id = submitted(key)
        after_intent(fn -> Application.delete_env(:exos, Governance) end)
        approve(key, id)
        assert ended(id) == "not_submitted"
        refute_received {:called, _, _}
        assert %{"reason" => "not_permitted"} = status(key, id)
      end
    end

    test "if the operation goes away while it waits", %{key: key} do
      # Without the operation nobody has the plan any more.
      id = submitted(key)
      Registry.withdraw("fixture.create")
      assert decide(key, id, decision(id, "approve")) == {409, "approval_closed"}
      not_run(key, id, "not_permitted")
    end

    test "if the provider resolves it to another plan than the approved one", %{key: key} do
      id = submitted(key)
      GovernedFixture.resolve_with(&{:ok, %{&1 | profiles: []}})
      approve(key, id)
      not_run(key, id, "not_permitted")
    end

    test "if nobody decides before the signed deadline", %{key: key} do
      deadline = now() + 5_000
      conn = submit(key, body(@input), %{"deadline" => deadline})
      %{"execution_id" => id, "stage" => "awaiting_approval"} = json_response(conn, 202)
      assert [%{"expires_at" => ^deadline}] = entries("approval_requested")
      late = decision(id, "approve")
      not_run(key, id, "expired")
      assert now() >= deadline
      assert decide(key, id, late) == {409, "approval_closed"}

      # The same write closes the request.
      assert %{current_state: "expired", expiry_sequence: closed} = Repo.get!(Approval, id)
      assert Repo.get!(Execution, id).journal_sequence == closed + 1
    end

    test "if nobody decides before the request expires, long before the deadline", %{key: key} do
      Application.put_env(:exos, :approval_ttl_ms, 1_500)
      on_exit(fn -> Application.delete_env(:exos, :approval_ttl_ms) end)
      id = submitted(key)
      %{deadline: deadline} = Repo.get!(Execution, id)
      not_run(key, id, "expired")
      assert now() < deadline
    end

    test "if its process is gone, once the request has expired", %{key: key} do
      Application.put_env(:exos, :approval_ttl_ms, 5_000)
      on_exit(fn -> Application.delete_env(:exos, :approval_ttl_ms) end)
      ids = for _ <- 1..2, do: submitted(key)
      for pid <- waiting(), do: DynamicSupervisor.terminate_child(Pending.Supervisor, pid)
      [read, swept] = ids
      :ok = Executions.close_expired()
      for id <- ids, do: assert(Repo.get!(Execution, id).current_state == "awaiting_approval")
      %{expires_at: expiry} = Repo.get!(Approval, swept)
      Process.sleep(max(expiry - now() + 1, 0))
      # Whoever asks for it closes it, and otherwise the sweep does.
      assert %{"stage" => "not_submitted"} = status(key, read)
      not_run(key, read, "expired")
      assert Repo.get!(Execution, swept).current_state == "awaiting_approval"
      :ok = Executions.close_expired()
      not_run(key, swept, "expired")
    end

    test "if the approver denies it, and that is final", %{key: key} do
      id = submitted(key)
      body = decision(id, "deny")
      assert decide(key, id, body) == {:ok, "deny"}

      # The denial and the end are one write.
      %{decision_sequence: decided} = Repo.get!(Approval, id)

      assert %{current_state: "not_submitted", reason: "approval_denied", journal_sequence: ended} =
               Repo.get!(Execution, id)

      assert ended == decided + 1
      not_run(key, id, "approval_denied")
      assert decide(key, id, %{body | "decision" => "approve"}) == {409, "already_decided"}
      assert [%{"decision" => "deny"}] = entries("approval_decided")
      assert entries("approval_expired") == []
    end

    test "if the intent cannot be recorded, and the approval stays unspent", %{key: key} do
      conn = submit(key, body(@input), %{"deadline" => now() + 5_000})
      id = json_response(conn, 202)["execution_id"]

      Repo.query!("""
      CREATE TRIGGER block_stage BEFORE UPDATE OF current_state ON executions
      WHEN NEW.current_state = 'running' BEGIN SELECT RAISE(ABORT, 'failed projection'); END
      """)

      approve(key, id)
      # Nobody knows a cause that ExOS could not record. It waits until its time is over.
      not_run(key, id, "expired")
      assert %{intent_sequence: nil, current_state: "approved"} = Repo.get!(Approval, id)
    end

    test "or not at all if the denial cannot end it", %{key: key} do
      id = submitted(key)

      Repo.query!("""
      CREATE TRIGGER block_stage BEFORE UPDATE OF current_state ON executions
      WHEN NEW.current_state = 'not_submitted' BEGIN SELECT RAISE(ABORT, 'failed projection'); END
      """)

      assert decide(key, id, decision(id, "deny")) == {503, "journal_unavailable"}
      assert Repo.get!(Approval, id).current_state == "pending"
      assert Repo.get!(Execution, id).current_state == "awaiting_approval"
      assert entries("approval_decided") == []
      Repo.query!("DROP TRIGGER block_stage")
      assert decide(key, id, decision(id, "deny")) == {:ok, "deny"}
    end

    test "if a check between the admission and the call to the provider fails", %{key: key} do
      test = self()

      fill = fn ->
        for _ <- 1..64 do
          case Task.Supervisor.start_child(ExOS.DispatchWorkers, Process, :sleep, [:infinity]) do
            {:ok, pid} -> send(test, {:filled, pid})
            {:error, :max_children} -> :ok
          end
        end
      end

      for {change, reason} <- [
            {fn _ -> Registry.withdraw("fixture.create") end, "not_permitted"},
            {&Process.sleep(max(&1 - now() + 1, 0)), "expired"},
            {fn _ -> fill.() end, "limit_exceeded"}
          ] do
        conn = submit(key, body(@input), %{"deadline" => now() + 5_000})
        id = json_response(conn, 202)["execution_id"]
        %{expires_at: expiry} = Repo.get!(Approval, id)
        after_intent(fn -> change.(expiry) end)
        approve(key, id)
        assert ended(id) == "not_submitted"
        :telemetry.detach("after-intent")
        for pid <- filled(), do: Task.Supervisor.terminate_child(ExOS.DispatchWorkers, pid)
        refute_received {:called, _, _}
        assert %{"approval_id" => ^id} = List.last(entries("capability_intent"))

        assert %{"submitted" => false, "reason" => ^reason, "code" => "revoked"} =
                 List.last(entries("capability_outcome"))

        assert %{"reason" => ^reason} = shown = status(key, id)
        refute is_map_key(shown, "error")
        assert Repo.get!(Approval, id).current_state == "consumed"
        Registry.register(GovernedFixture.Write)
      end

      assert {:ok, _} = Replay.rebuild()
    end

    test "if the caller already has too many waiting", %{key: key} do
      ids = for _ <- 1..16, do: submitted(key)
      receipt = json_response(submit(key, body(@input)), 202)
      assert %{"stage" => "not_submitted", "reason" => "limit_exceeded"} = receipt
      refute_received {:planned, _}
      assert %{"code" => "limit_exceeded"} = List.last(entries("capability_denied"))
      assert length(waiting()) == 16

      # A place is free again after a decision.
      [first | _] = ids
      assert decide(key, first, decision(first, "deny")) == {:ok, "deny"}
      assert ended(first) == "not_submitted"
      submitted(key)
    end
  end

  describe "a decision" do
    test "given for a local call or named by the host does not count", %{key: key} do
      agent = %{gateway: "macus", principal: "agent:claude", target: host_id(), scopes: @submit}
      owner = %{agent | principal: "owner", scopes: ["approvals.decide"]}
      {:ok, %{result: plan}} = Dispatcher.dry_run(agent, "fixture.create", "1", @input)
      {:ok, :approve} = Approvals.decide(owner, plan, :approve)

      Application.put_env(:exos, Executions, %{
        {"macus", "agent:claude", host_id()} => %{
          read_own: true,
          submit: [{"fixture.create", "1", @input}],
          approved: %{"bound" => plan.approval_id}
        }
      })

      receipt = json_response(submit(key, body(@input, %{}, "bound")), 202)
      assert receipt["stage"] == "awaiting_approval"
      refute_received {:called, _, _}
      assert Repo.get!(Approval, plan.approval_id).intent_sequence == nil
      assert Repo.get!(Approval, receipt["execution_id"]).current_state == "pending"
    end
  end

  describe "the feed" do
    setup do
      host = {"macus", "agent:claude", host_id()}
      Application.put_env(:exos, Executions, %{host => %{read_own: true}})
      Application.put_env(:exos, Audit, %{{"macus", "owner", host_id()} => ["journal.read"]})
      on_exit(fn -> Application.delete_env(:exos, Audit) end)
    end

    test "has one event of the approval request for each reader", %{key: key} do
      id = submitted(key)
      %{request_sequence: asked, plan_sha256: plan} = Repo.get!(Approval, id)
      stage = %{"stage" => "awaiting_approval", "execution_id" => id, "sequence" => asked}

      own = feed(key, "agent:claude", ["executions.read"])
      assert List.last(own) == {"execution", stage}
      assert for({_, e} <- own, do: e["stage"]) == ["recorded", "awaiting_approval"]
      # It names neither the approval nor its plan.
      refute inspect(own) =~ plan

      all = feed(key, "owner", ["journal.read"])
      assert [{"execution", %{"stage" => "recorded"}}, {"approval", request}] = all
      assert Map.take(request, Map.keys(stage)) == stage

      assert %{"approval_id" => ^id, "status" => "pending", "step_id" => "create"} = request
      assert request["plan_sha256"] == plan

      # The history of one execution has no other events, so it keeps this one.
      one = feed(key, "owner", ["executions.read", "journal.read"], "/executions/#{id}/events")
      assert List.last(one) == {"execution", stage}

      claims = %{"principal" => "owner", "scopes" => ["journal.read"]}
      shown = json_response(signed(key, "GET", "/executions", nil, claims), 200)
      assert [%{"execution_id" => ^id, "step_id" => "create"} = item] = shown["approvals"]
      refute is_map_key(item, "stage")
      assert [%{"execution_id" => ^id, "stage" => "awaiting_approval"}] = shown["executions"]

      # The submitter reads neither the entry nor the preview.
      claims = %{"principal" => "agent:claude", "scopes" => ["executions.read", "journal.read"]}
      path = "/journal/#{asked}/content"
      assert json_response(signed(key, "GET", path, nil, claims), 404)
    end

    test "gives the reason of every end to everybody who may read it", %{key: key} do
      id = submitted(key)
      assert decide(key, id, decision(id, "deny")) == {:ok, "deny"}
      own = feed(key, "agent:claude", ["executions.read"])
      last = %{"stage" => "not_submitted", "reason" => "approval_denied"}
      assert {"execution", ended} = List.last(own)
      assert Map.take(ended, ["stage", "reason"]) == last
      assert {"execution", ^ended} = List.last(feed(key, "owner", ["journal.read"]))
      for {_, e} <- Enum.drop(own, -1), do: refute(is_map_key(e, "reason"))
    end
  end

  # The write can also have been ended by somebody other than its own process.
  defp final(id) do
    case Repo.get!(Execution, id).current_state do
      state when state in ["recorded", "awaiting_approval", "running"] ->
        Process.sleep(5)
        final(id)

      state ->
        state
    end
  end

  test "an approval, a denial, another end and a new delivery at once give one end", %{key: key} do
    ends =
      for _ <- 1..12 do
        body = body(@input)
        id = json_response(submit(key, body), 202)["execution_id"]
        [yes, no] = for choice <- ["approve", "deny"], do: decision(id, choice)
        again = admitted(key, body)

        [approved, denied | _] =
          [
            fn -> decide(key, id, yes) end,
            fn -> decide(key, id, no) end,
            fn -> Executions.close(id, "restarted") end,
            fn -> Executions.submit(again, body) end
          ]
          |> Enum.with_index()
          |> Enum.shuffle()
          |> Enum.map(fn {run, at} -> {at, Task.async(run)} end)
          |> Enum.sort()
          |> Enum.map(fn {_, task} -> Task.await(task) end)

        state = final(id)
        called = receive(do: ({:called, _, _} -> 1), after: (0 -> 0))
        refute_received {:called, _, _}
        assert called == if(state == "succeeded", do: 1, else: 0)
        assert state in ["succeeded", "not_submitted"]
        # Both decisions never count.
        refute match?({{:ok, _}, {:ok, _}}, {approved, denied})
        if state == "succeeded", do: assert(approved == {:ok, "approve"})
        reason = Repo.get!(Execution, id).reason
        assert reason == "approval_denied" == (denied == {:ok, "deny"})
        refute Repo.get!(Approval, id).current_state == "pending"
        {state, reason}
      end

    assert length(ends) == 12
    assert {:ok, _} = Replay.verify()
    assert {:ok, _} = Replay.rebuild()
  end

  describe "a repeated submission" do
    test "returns the write also after its permission went away, and starts nothing",
         %{key: key} do
      withdraw = [
        fn -> grants(%{"grants" => []}) end,
        fn -> stop_supervised!(Store) end,
        fn -> Application.delete_env(:exos, Governance) end,
        fn -> Registry.withdraw("fixture.create") end
      ]

      body = body(@input)
      id = json_response(submit(key, body), 202)["execution_id"]
      assert_received {:planned, _}

      for change <- withdraw do
        change.()
        conn = submit(key, body, %{"scopes" => ["executions.read"]})

        assert %{"execution_id" => ^id, "stage" => "awaiting_approval"} =
                 json_response(conn, 202)

        refused(submit(key, body(@input)), 403, "execution_forbidden")
      end

      refute_received {:planned, _}
      refute_received {:called, _, _}
      assert Repo.aggregate(Execution, :count) == 1
    end

    test "names nothing to a caller who may no longer read it", %{key: key} do
      body = body(@input)
      id = json_response(submit(key, body), 202)["execution_id"]
      conn = submit(key, body, %{"scopes" => @submit -- ["executions.read"]})

      assert json_response(conn, 403) == %{
               "error" => %{
                 "code" => "execution_not_readable",
                 "message" => "the submission is recorded, but you may not read it",
                 "retryable" => false
               }
             }

      assert get_resp_header(conn, "location") == []
      refute conn.resp_body =~ id

      # Nobody else learns even that it is theirs.
      other = put_in(body, ["steps", Access.at(0), "input", "name"], "other")

      for {body, claims} <- [
            {body, %{"principal" => "agent:pi"}},
            {body, %{"principal" => "agent:pi", "scopes" => []}},
            {other, %{}},
            {other, %{"scopes" => []}}
          ],
          do: refused(submit(key, body, claims), 409, "dispatch_conflict")
    end

    test "proves with execution_forbidden that nothing exists", %{key: key} do
      body = body(@input)
      forbidden = submit(key, body, %{"scopes" => ["executions.read"]})
      refused(forbidden, 403, "execution_forbidden")
      nothing_happened()

      # The first delivery was admitted in time, and gets to the intake too late.
      admitted = put_in(admitted(key, body).assertion.deadline, now() - 1)
      assert Executions.submit(admitted, body) == {:error, :assertion_expired}
      nothing_happened()
    end

    test "waits like the first one until somebody was asked", %{key: key} do
      test = self()

      GovernedFixture.resolve_with(fn plan ->
        send(test, {:resolving, self()})
        receive do: (:go -> {:ok, plan})
      end)

      body = body(@input)
      first = Task.async(fn -> json_response(submit(key, body), 202) end)
      assert_receive {:resolving, provider}, 2_000
      second = Task.async(fn -> json_response(submit(key, body), 202) end)
      assert Task.yield(second, 200) == nil
      send(provider, :go)
      answers = Task.await_many([first, second])
      assert [%{"stage" => "awaiting_approval"}] = Enum.uniq(answers)
      refute_received {:resolving, _}
    end
  end

  describe "a restart of ExOS" do
    test "ends each write that waits, also an approved one, before anything is served",
         %{key: key} do
      [waits, approved] = bodies = for name <- ["a", "b"], do: body(%{@input | "name" => name})
      ids = for body <- bodies, do: json_response(submit(key, body), 202)["execution_id"]
      [_, second] = ids
      test = self()

      # Approved, and not admitted before the provider has resolved it again.
      GovernedFixture.resolve_with(fn plan ->
        send(test, {:resolving, self()})
        receive do: (:go -> {:ok, plan})
      end)

      late = decision(hd(ids), "approve")
      approve(key, second)
      assert_receive {:resolving, _}, 2_000
      assert Repo.get!(Approval, second).current_state == "approved"
      assert Repo.get!(Execution, second).current_state == "awaiting_approval"
      GovernedFixture.resolve_with(&{:ok, &1})
      restart()

      for id <- ids do
        assert %{current_state: "not_submitted", reason: "restarted"} = Repo.get!(Execution, id)
      end

      # Nobody can decide on it any more, and the approved one keeps its decision.
      assert [%{"approval_id" => closed}] = entries("approval_expired")
      assert closed == hd(ids)
      assert decide(key, hd(ids), late) == {409, "approval_closed"}
      assert Repo.get!(Approval, second).current_state == "approved"

      :ok = Registry.register(GovernedFixture.Write)

      for {body, id} <- Enum.zip([waits, approved], ids) do
        assert %{"execution_id" => ^id, "stage" => "not_submitted", "reason" => "restarted"} =
                 json_response(submit(key, body), 202)

        not_run(key, id, "restarted")
      end

      assert %{"stage" => "awaiting_approval"} = json_response(submit(key, body(@input)), 202)
    end

    test "ends one whose plan was never resolved, and nothing else", %{key: key} do
      host = {"macus", "agent:claude", host_id()}
      listed = %{read_own: true, submit: [{"plain", "1", @input}]}
      Application.put_env(:exos, Executions, %{host => listed})
      core = json_response(submit(key, body(@input, %{"operation_id" => "plain"})), 202)
      done = submitted(key)
      approve(key, done)
      assert ended(done) == "succeeded"
      assert_received {:called, _, _}
      test = self()

      GovernedFixture.resolve_with(fn _ ->
        send(test, :resolving)
        Process.sleep(:infinity)
      end)

      tasks =
        for name <- ["a", "b"] do
          task =
            Task.async(fn ->
              json_response(submit(key, body(%{@input | "name" => name})), 202)
            end)

          assert_receive :resolving, 2_000
          task
        end

      :ok = Elixir.Supervisor.terminate_child(ExOS.Supervisor, ExOS.Capability.Runtime)
      [first, second] = for %{"execution_id" => id} <- Task.await_many(tasks), do: id
      for id <- [first, second], do: assert(Repo.get!(Execution, id).current_state == "recorded")

      # A submission that finds no runtime ends here, because the start may have passed it.
      agent = %{gateway: "macus", principal: "agent:claude", target: host_id(), scopes: @submit}

      step = %{
        step_id: "create",
        operation_id: "fixture.create",
        contract_version: "1",
        input: @input
      }

      :ok = Pending.start(agent, step, Repo.get!(Execution, first))
      assert %{current_state: "not_submitted", reason: "restarted"} = Repo.get!(Execution, first)
      assert Repo.get!(Execution, second).current_state == "recorded"

      {:ok, _} = Elixir.Supervisor.restart_child(ExOS.Supervisor, ExOS.Capability.Runtime)
      assert %{current_state: "not_submitted", reason: "restarted"} = Repo.get!(Execution, second)
      assert Repo.get!(Execution, done).current_state == "succeeded"
      assert Repo.get!(Execution, core["execution_id"]).current_state == "recorded"
      assert {:ok, _} = Replay.verify()
    end
  end

  test "a lost answer of the provider leaves the write indeterminate and never repeats it",
       %{key: key} do
    Registry.withdraw("fixture.create")
    :ok = Registry.register(LostReply)
    body = body(@input)
    id = json_response(submit(key, body), 202)["execution_id"]
    approve(key, id)
    assert ended(id) == "indeterminate"
    assert_received {:called, _, _}
    assert %{"stage" => "indeterminate"} = receipt = json_response(submit(key, body), 202)
    refute is_map_key(receipt, "reason")
    assert decide(key, id, decision(id, "approve")) == {:ok, "approve"}
    refute_received {:called, _, _}
    assert {:ok, _} = Replay.verify()
  end

  test "an approval that the host names cannot run a write that never waited", %{key: key} do
    agent = %{gateway: "macus", principal: "agent:claude", target: host_id(), scopes: @submit}
    owner = %{agent | principal: "owner", scopes: ["approvals.decide"]}
    {:ok, %{result: plan}} = Dispatcher.dry_run(agent, "fixture.create", "1", @input)
    {:ok, :approve} = Approvals.decide(owner, plan, :approve)
    assert_received {:planned, _}

    # As if the operation had appeared after the intake recorded the step as a core one.
    host = {"macus", "agent:claude", host_id()}
    listed = %{read_own: true, submit: [{"plain", "1", @input}]}
    Application.put_env(:exos, Executions, %{host => listed})
    conn = submit(key, body(@input, %{"operation_id" => "plain"}))
    assert %{"stage" => "recorded", "execution_id" => id} = json_response(conn, 202)

    step = %{
      step_id: "create",
      operation_id: "fixture.create",
      contract_version: "1",
      input: @input
    }

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch_recorded(agent, step, id, fn -> true end, plan.approval_id)

    assert Repo.get!(Approval, plan.approval_id).intent_sequence == nil
    assert Repo.get!(Execution, id).current_state == "denied"
    refute_received {:planned, _}
    refute_received {:called, _, _}

    # The other way round, a write that waited cannot run as an operation of ExOS core.
    waiting = submitted(key)
    Registry.withdraw("fixture.create")
    :ok = Registry.register(CoreWrite)
    Application.put_env(:exos, Dispatcher, %{core(agent) => [core_grant()]})

    assert {:error, %{code: :approval_required, reason: "not_permitted"}} =
             Dispatcher.dispatch_approved(agent, step, waiting, nil)

    refute_received {:called, _, _}
  end

  defp core(a), do: {a.gateway, a.principal, a.target, "fixture.create", "1"}
  defp core_grant, do: %{permissions: ["incus.write"], resources: %{"project" => "agents"}}

  test "a waiting write does not show its input to an inspection of the process", %{key: key} do
    submitted(key)
    [pid] = waiting()
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ "private-name"
  end

  test "a write that crashes leaves its input and plan out of the log", %{key: key} do
    submitted(key)
    [pid] = waiting()
    level = Logger.level()
    Logger.configure(level: :debug, handle_sasl_reports: true)
    on_exit(fn -> Logger.configure(level: level, handle_sasl_reports: false) end)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug, metadata: :all], fn ->
        ref = Process.monitor(pid)
        # The arguments of the function that raises have the whole plan.
        reason = catch_exit(GenServer.call(pid, {:decide, :no_caller, :no_decision}, 2_000))
        assert_receive {:DOWN, ^ref, _, _, {:write_failed, FunctionClauseError}}, 2_000
        refute inspect(reason, limit: :infinity) =~ "private-name"
      end)

    assert log =~ "write_failed"
    refute log =~ "private-name"
  end

  test "a host entry cannot replace the missing policy mode after admission", %{key: key} do
    GovernedFixture.allow_writes(["agents"])
    id = submitted(key)
    test = self()

    after_intent(fn ->
      :ok = :sys.suspend(Budget)
      send(test, :admitted)
    end)

    try do
      approve(key, id)
      assert_receive :admitted, 10_000
      stop_supervised!(Store)
      assert Store.mode() == nil
    after
      :ok = :sys.resume(Budget)
    end

    assert ended(id) == "not_submitted"
    assert [%{"execution_id" => ^id}] = entries("capability_intent")

    assert [%{"execution_id" => ^id, "submitted" => false, "reason" => "not_permitted"}] =
             entries("capability_outcome")

    refute_received {:called, _, _}
    assert {:ok, _} = Replay.verify()
  end

  test "a local dispatch cannot replan a recorded execution's approval", %{key: key} do
    id = submitted(key)
    record_approval(id)
    agent = %{gateway: "macus", principal: "agent:claude", target: host_id(), scopes: @submit}

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch(agent, "fixture.create", "1", @input, id)

    refute_received {:planned, _}
    refute_received {:called, _, _}
    assert entries("capability_intent") == []
    assert Repo.get!(Approval, id).current_state == "approved"

    approve(key, id)
    assert ended(id) == "succeeded"
    assert_received {:called, _, @input}
    refute_received {:called, _, _}
  end

  test "a project that closes between the admission and the call does not stop the write", ctx do
    %{key: key} = ctx
    id = submitted(key)
    {:ok, current} = Store.current()
    %{"policy" => first} = ExOS.Policy.evidence(current)

    closing =
      Task.async(fn ->
        assert_receive :admitted, 10_000

        try do
          baseline(%{"grants" => []})
        after
          :ok = :sys.resume(Budget)
        end
      end)

    # Holds the worker that calls the provider.
    after_intent(fn ->
      :ok = :sys.suspend(Budget)
      send(closing.pid, :admitted)
    end)

    approve(key, id)
    assert ended(id) == "succeeded"
    assert {:ok, :activated} = Task.await(closing, 30_000)
    assert_received {:called, _, @input}
    refute_received {:called, _, _}
    assert [%{"policy" => ^first}] = entries("capability_intent")
    assert [%{"policy" => ^first, "code" => "ok"}] = entries("capability_outcome")
    refused(submit(key, body(@input)), 403, "execution_forbidden")
  end

  test "an agent that the owner adds later creates only through the gateway of its entry", ctx do
    %{key: key} = ctx
    new = [%{"gateway" => "macus", "prefix" => "agent:"}]

    baseline(%{
      "grants" => [GovernedFixture.grant(%{"new_principals" => new})]
    })

    grants(%{
      "grants" => [GovernedFixture.grant(%{"principals" => ["agent:claude", "agent:new"]})]
    })

    for {name, gateway, open?} <- [
          {"agent:new", "macus", true},
          {"agent:new", "opsmaru", false},
          # A name in `principals` counts from every gateway of the seed.
          {"agent:claude", "macus", true},
          {"agent:claude", "opsmaru", true}
        ] do
      conn = submit(key, body(@input), %{"principal" => name, "gateway" => gateway})

      if open?,
        do: assert(%{"stage" => "awaiting_approval"} = json_response(conn, 202)),
        else: refused(conn, 403, "execution_forbidden")
    end
  end

  test "a write of ExOS core still needs its exact input in the host configuration",
       %{key: key} do
    Registry.withdraw("fixture.create")
    :ok = Registry.register(CoreWrite)
    # Neither the policy nor the host's entry for a governed write opens it.
    refused(submit(key, body(@input)), 403, "execution_forbidden")
    host = {"macus", "agent:claude", host_id()}
    listed = %{read_own: true, submit: [{"fixture.create", "1", @input}]}
    Application.put_env(:exos, Executions, %{host => listed})
    other = %{@input | "name" => "other"}
    refused(submit(key, body(other)), 403, "execution_forbidden")
    assert Repo.aggregate(Execution, :count) == 0

    # With it, the approval still has to be in the host configuration.
    conn = submit(key, body(@input))
    assert %{"stage" => "denied", "error" => %{"code" => code}} = json_response(conn, conn.status)
    assert code in ["approval_required", "unavailable"]
    refute_received {:called, _, _}
  end

  test "the contract of a governed write names the project and limits the input" do
    write = GovernedFixture.Write.descriptor()
    read = GovernedFixture.Read.descriptor()
    assert Capability.valid?(write) and Capability.valid?(read)
    refute Capability.valid?(Map.delete(write, :max_input_bytes))

    for max <- [0, 1_048_577, "96", nil],
        do: refute(Capability.valid?(%{write | max_input_bytes: max}))

    for fields <- [[], ["name"], ["project", "name"]],
        do: refute(Capability.valid?(%{write | resource_fields: fields}))

    # The limit has no meaning anywhere else.
    refute Capability.valid?(Map.put(read, :max_input_bytes, 96))
    refute Capability.valid?(Map.put(CoreWrite.descriptor(), :max_input_bytes, 96))
    assert Capability.valid?(CoreWrite.descriptor())
  end

  test "core cannot stand in for a provider that is not enabled", %{key: key} do
    # Everything else about this contract is valid, and everybody allows it.
    assert Capability.valid?(%{Create.descriptor() | operation_id: "incus.create"})
    assert {:error, :invalid_capability} = Registry.register(Create)

    allowed = %{"grants" => [PolicyFixtures.grant()]}

    baseline(allowed)
    grants(allowed)
    {:ok, policy} = Store.current()

    caller = %{gateway: "macus", principal: "agent:claude", target: host_id()}

    assert ExOS.Policy.granted_namespaces(policy, caller, "incus_instance_create") == ["agents"]

    create = body(@input, %{"operation_id" => "incus_instance_create"})
    refused(submit(key, create), 403, "execution_forbidden")
    nothing_happened()
  end
end
