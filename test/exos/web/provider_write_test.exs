defmodule ExOS.Web.ProviderWriteTest do
  @moduledoc """
  A create of an external provider, from the submission to its end. The provider is a
  script. `ExOS.Web.IncusCreateTest` does the same with the packaged one.
  """
  use ExOS.ProviderWriteCase

  alias ExOS.Capability.{Approval, Approvals, Audit, Budget, Governance, Registry}
  alias ExOS.{Dispatcher, Journal, ProviderFixture, Providers, Repo}
  alias ExOS.Executions.{Execution, Submitted}
  alias ExOS.Journal.{Entry, Replay}
  alias ExOS.Policy
  alias ExOS.Policy.Store

  defp waits(key, body \\ create()) do
    receipt = json_response(submit(key, body), 202)
    assert %{"stage" => "awaiting_approval", "execution_id" => id} = receipt
    assert_received {:planned, _}
    id
  end

  defp count(id) do
    receive do
      {:submitted, %{"execution_id" => ^id}, _} -> 1 + count(id)
    after
      0 -> 0
    end
  end

  test "sends the approved plan once and follows the receipt to its end", %{key: key} do
    provider = scripted()
    id = waits(key)
    refute_received {:submitted, _, _}
    approve(key, id)

    assert_receive {:submitted, body, headers}, 2_000
    [%{"policy" => %{"digest" => policy}} = intent] = entries("capability_intent")

    assert body == %{
             "provider" => "exos-incus",
             "target" => host_id(),
             "generation" => "7",
             "operation_id" => "incus_instance_create",
             "contract_version" => "1",
             "execution_id" => id,
             "step_id" => "create",
             "guard" => "guard-1",
             "plan" => %{"marked-plan" => "web"},
             "policy" => policy,
             "restricted" => []
           }

    headers = Map.new(headers)
    assert headers["exos-plan-digest"] == plan_digest()
    %{"provider" => %{"id" => "exos-incus", "generation" => "7", "submit_by" => by}} = intent
    assert headers["exos-deadline"] == to_string(by)

    reaches(id, "running", native())
    assert %{"stage" => "running", "native_operation_id" => native} = status(key, id)
    assert native == native()

    progress(provider, id, completed())
    reaches(id, "succeeded")
    assert %{"stage" => "succeeded", "native_operation_id" => ^native} = status(key, id)

    assert journal(id) == [
             {"execution_recorded", nil},
             {"approval_requested", nil},
             {"capability_intent", nil},
             {"capability_accepted", nil},
             {"capability_outcome", "ok"}
           ]

    assert {:ok, _} = Replay.verify()
    assert {:ok, _} = Replay.rebuild()
    assert %{current_state: "succeeded", native_operation_id: ^native} = Repo.get!(Execution, id)
    assert count(id) == 0
    refute_received {:planned, _}

    # The result is only there sealed, and nothing names the plan, its digest or the project.
    outcome = Repo.get_by!(Entry, kind: "capability_outcome")
    assert Jason.decode!(open_content(outcome))["operation"] == %{"note" => "marked-result"}
    entries = Repo.all(Entry)
    text = inspect(for(e <- entries, do: Journal.metadata(e)), limit: :infinity)
    for mark <- ["marked", plan_digest(), "agents\""], do: refute(text =~ mark)
  end

  test "a failed operation of the backend ends the write as failed", %{key: key} do
    provider = scripted()
    id = waits(key)
    approve(key, id)
    reaches(id, "running", native())
    progress(provider, id, completed("failed"))
    reaches(id, "failed")
    assert %{"stage" => "failed"} = status(key, id)
    assert count(id) == 1
  end

  # The end of a write, with no more than one submission.
  defp ends(key, id, stage, reason \\ nil) do
    until(fn ->
      Repo.get!(Execution, id).current_state not in ["awaiting_approval", "running"]
    end)

    assert {stage, reason} == {status(key, id)["stage"], status(key, id)["reason"]}
    assert waiting() == [] or ended(id)
    assert {:ok, _} = Replay.verify()
  end

  defp open_intent(id) do
    open = Submitted.intents(Submitted.open())
    [intent] = for i <- open, Journal.metadata(i)["execution_id"] == id, do: i
    intent
  end

  describe "the answer to a submission" do
    # Nothing was submitted, and the provider says so.
    for {kind, status, reason} <- [
          {"guard_mismatch", 409, "provider_refused"},
          {"busy", 503, "provider_unavailable"}
        ] do
      test "#{kind} ends the write as not_submitted", %{key: key} do
        provider = scripted()
        script(provider, :refusal, error(unquote(status), unquote(kind)))
        id = waits(key)
        approve(key, id)
        ends(key, id, "not_submitted", unquote(reason))
        assert count(id) == 1
        assert List.last(journal(id)) == {"capability_outcome", "revoked"}
      end
    end

    test "not_submitted in the receipt ends it in the same way", %{key: key} do
      provider = scripted()

      answer =
        &{200, %{"receipt" => Map.merge(&1, %{"stage" => "not_submitted", "native_ref" => nil})}}

      script(provider, :submit, answer)
      stop_follower()
      id = waits(key)
      approve(key, id)
      ends(key, id, "not_submitted", "provider_refused")
      assert count(id) == 1
    end

    # Something may have been submitted, so only the receipt counts.
    for {name, answer} <- [
          {"an unknown error", quote(do: fn _ -> error(500, "surprise") end)},
          {"a lost connection", quote(do: fn _ -> exit(:shutdown) end)}
        ] do
      test "#{name} leaves it running until the receipt says more", %{key: key} do
        provider = scripted()
        script(provider, :submit, unquote(answer))
        stop_follower()
        id = waits(key)
        approve(key, id)
        assert ended(id) == "running"
        assert %{"stage" => "running"} = shown = status(key, id)
        refute is_map_key(shown, "native_operation_id")

        start_follower(provider.root)
        reaches(id, "running", native())
        progress(provider, id, completed())
        ends(key, id, "succeeded")
        assert count(id) == 1
      end
    end
  end

  describe "a write that a provider may have got" do
    setup do
      {:ok, provider: scripted()}
    end

    test "goes on after a restart of ExOS, which submits nothing", ctx do
      %{key: key, provider: provider} = ctx
      id = waits(key)
      approve(key, id)
      reaches(id, "running", native())
      stop_follower()
      restart()
      assert Repo.get!(Execution, id).current_state == "running"
      progress(provider, id, completed())
      start_follower(provider.root)
      ends(key, id, "succeeded")
      assert count(id) == 1
    end
  end

  describe "an indeterminate write" do
    setup %{key: key} do
      provider = scripted()
      stop_follower()
      {:ok, provider: provider, id: waits(key)}
    end

    # The provider is away for longer than ExOS waits for the end.
    defp given_up(key, id, native) do
      approve(key, id)
      reaches(id, "running", native)
      intent = open_intent(id)
      late = %{intent | recorded_at: System.os_time(:millisecond) - :timer.hours(30)}
      assert Submitted.record(late, :unknown, 0) == :ended
      ends(key, id, "indeterminate")
      assert Submitted.open() == []
      assert [^intent] = Submitted.unresolved(0, 10)
      assert Submitted.unresolved(intent.sequence, 10) == []
      intent
    end

    for {status, stage, code} <- [
          {"completed", "succeeded", "ok"},
          {"failed", "failed", "failed"}
        ] do
      test "is #{stage} once its provider is back with the receipt", ctx do
        %{key: key, provider: provider, id: id} = ctx
        given_up(key, id, native())
        lost = Repo.get_by!(Entry, kind: "capability_outcome")
        progress(provider, id, completed(unquote(status)))
        # Also in a runtime that has never seen this write.
        restart()
        start_follower(provider.root, late_interval: 20)
        reaches(id, unquote(stage))
        ends(key, id, unquote(stage))
        assert status(key, id)["native_operation_id"] == native()
        assert count(id) == 1
        assert Submitted.unresolved(0, 10) == []

        assert [_, _, _, _, {"capability_outcome", "indeterminate"}, last] = journal(id)
        assert last == {"capability_reconciled", unquote(code)}
        entry = Repo.get_by!(Entry, kind: "capability_reconciled")
        assert Journal.metadata(entry)["outcome_sequence"] == lost.sequence
        assert Jason.decode!(open_content(entry))["status"] == unquote(status)

        # The submitter may read it like any other result, and another agent may not.
        content = fn agent ->
          claims = %{"principal" => agent, "scopes" => ["executions.read"]}
          signed(key, "GET", "/journal/#{entry.sequence}/content", nil, claims).status
        end

        assert {content.("agent:claude"), content.("agent:pi")} == {200, 403}

        operator = {"macus", "owner", host_id()}
        Application.put_env(:exos, Audit, %{operator => ["journal.read"]})
        caller = %{gateway: "macus", principal: "owner", target: host_id()}
        caller = Map.put(caller, :scopes, ["journal.read"])
        assert {:ok, history} = Audit.lookup(caller, id)
        assert List.last(history).kind == "capability_reconciled"
        assert length(history) == 6

        before = Repo.get!(Execution, id)
        assert {:ok, _} = Replay.rebuild()
        assert Repo.get!(Execution, id) == before
      end
    end
  end

  describe "the plan" do
    # Everything that a crash or an operator's tool can print, at the most detailed level.
    defp printed(fun) do
      level = Logger.level()
      Logger.configure(level: :debug, handle_sasl_reports: true)
      on_exit(fn -> Logger.configure(level: level, handle_sasl_reports: false) end)
      ExUnit.CaptureLog.capture_log([level: :debug, metadata: :all], fun)
    end

    defp pid(id) do
      [{pid, _}] = Elixir.Registry.lookup(ExOS.Executions.Pending.Names, id)
      pid
    end

    test "is in no log, status or crash report of a write that waits", %{key: key} do
      scripted()
      id = waits(key, create(%{"project" => "agents", "name" => "marked-name"}))
      assert inspect(:sys.get_state(pid(id)), limit: :infinity) =~ "marked-plan"
      refute inspect(:sys.get_status(pid(id)), limit: :infinity) =~ "marked-plan"

      log =
        printed(fn ->
          # The arguments of the function that raises have the whole plan.
          pid = pid(id)
          ref = Process.monitor(pid)
          reason = catch_exit(GenServer.call(pid, {:decide, :no_caller, :no_decision}, 2_000))
          assert_receive {:DOWN, ^ref, _, _, {:write_failed, FunctionClauseError}}, 2_000
          refute inspect(reason, limit: :infinity) =~ "marked"
        end)

      assert log =~ "write_failed"
      for mark <- ["marked", plan_digest(), "guard-1"], do: refute(log =~ mark)
      restart()
      ends(key, id, "not_submitted", "restarted")
      assert count(id) == 0
    end

    test "is in no log or crash report of a write that breaks when it starts", %{key: key} do
      scripted()
      id = waits(key, create(%{"project" => "agents", "name" => "marked-name"}))

      # The plan in memory is damaged, so what gets it raises.
      :sys.replace_state(pid(id), &put_in(&1.resolved.submission.write, "marked"))

      log =
        printed(fn ->
          ref = Process.monitor(pid(id))
          approve(key, id)
          assert_receive {:DOWN, ^ref, _, _, {:write_failed, _}}, 2_000
        end)

      assert log =~ "write_failed"
      for mark <- ["marked", plan_digest(), "guard-1"], do: refute(log =~ mark)
      restart()
      ends(key, id, "not_submitted", "restarted")
      assert count(id) == 0
    end

    test "is in no log of a submission that breaks", %{key: key} do
      provider = scripted()
      script(provider, :submit, fn _ -> exit(:shutdown) end)
      id = waits(key)

      log =
        printed(fn ->
          approve(key, id)
          assert ended(id) == "running"
        end)

      for mark <- ["marked-plan", plan_digest(), "guard-1"], do: refute(log =~ mark)
    end
  end

  describe "the intent" do
    test "is in the journal before the provider hears of the plan", %{key: key} do
      provider = scripted()
      test = self()

      script(provider, :submit, fn receipt ->
        kinds = for e <- Repo.all(Entry), do: e.kind
        state = Repo.get!(Execution, receipt["execution_id"]).current_state
        send(test, {:journal, "capability_intent" in kinds, state})
        {200, %{"receipt" => receipt}}
      end)

      id = waits(key)
      approve(key, id)
      assert_receive {:journal, true, "running"}, 2_000
    end

    test "that cannot be recorded keeps the plan here", %{key: key} do
      scripted()
      id = waits(key)
      :ok = :sys.suspend(Budget)
      approve(key, id)

      Repo.query!("""
      CREATE TRIGGER full BEFORE INSERT ON journal_entries WHEN NEW.kind = 'capability_intent'
      BEGIN SELECT RAISE(ABORT, 'no space'); END
      """)

      :ok = :sys.resume(Budget)
      [{pid, _}] = Elixir.Registry.lookup(ExOS.Executions.Pending.Names, id)
      until(fn -> :sys.get_state(pid).run == :done end)
      assert Repo.get!(Execution, id).current_state == "awaiting_approval"
      assert Repo.get!(Approval, id).current_state == "approved"
      assert count(id) == 0
      Repo.query!("DROP TRIGGER full")
      send(pid, :expired)
      ends(key, id, "not_submitted", "expired")
      assert count(id) == 0
    end

    # The policy decides for the last time when the intent is recorded.
    test "completes under its policy if another one activates before the call", %{key: key} do
      provider = scripted()
      id = waits(key)
      first = policy()
      digest = first["digest"]
      test = self()

      withdrawal =
        Task.async(fn ->
          assert_receive :admitted, 10_000

          try do
            grant(%{}, %{"grants" => []})
            send(test, :withdrawn)
          after
            :ok = :sys.resume(Budget)
          end
        end)

      # Holds the worker that calls the provider.
      hold = fn ->
        :ok = :sys.suspend(Budget)
        send(withdrawal.pid, :admitted)
      end

      assert admitted_while(key, id, hold) == "running"
      :withdrawn = Task.await(withdrawal, 30_000)
      assert policy() != first

      {:messages, messages} = Process.info(self(), :messages)
      order = for m <- messages, m == :withdrawn or elem(m, 0) == :submitted, do: m
      assert [:withdrawn, {:submitted, %{"execution_id" => ^id, "policy" => ^digest}, _}] = order

      progress(provider, id, completed())
      ends(key, id, "succeeded")
      assert count(id) == 1
      assert [%{"policy" => ^first}] = entries("capability_intent")
      assert [%{"policy" => ^first, "code" => "ok"}] = entries("capability_outcome")

      # The next one falls under the new policy.
      refused(submit(key, create()), 403, "execution_forbidden")
    end
  end

  defp policy do
    {:ok, policy} = Store.current()
    Policy.evidence(policy)["policy"]
  end

  describe "nothing is submitted" do
    # Holds the write between its approval and its admission. It has passed its first checks
    # when it asks for its slot, so `change` cannot come before them.
    defp approved_while(key, id, change) do
      budget = Process.whereis(Budget)
      :ok = :sys.suspend(budget)
      approve(key, id)

      until(fn ->
        {:messages, messages} = Process.info(budget, :messages)
        Enum.any?(messages, &match?({:"$gen_call", _, {:reserve, _, _}}, &1))
      end)

      change.()
      :ok = :sys.resume(Budget)
      ended(id)
    end

    # Holds it right before the transaction of its admission, when every earlier check has
    # passed. So only what that transaction reads itself can refuse it. `entry` is a write of
    # the journal that is made just before it.
    defp admitting_while(key, id, change, entry \\ nil) do
      writer = Process.whereis(ExOS.Journal.Writer)
      queued = fn n -> Process.info(writer, :message_queue_len) == {:message_queue_len, n} end
      :ok = :sys.suspend(Budget)
      approve(key, id)
      :ok = :sys.suspend(writer)
      first = if entry, do: Task.async(entry)
      ahead = if entry, do: 1, else: 0
      until(fn -> queued.(ahead) end)
      :ok = :sys.resume(Budget)
      until(fn -> queued.(ahead + 1) end)
      change.()
      :ok = :sys.resume(writer)
      if first, do: Task.await(first)
      ended(id)
    end

    # Holds it between its admission, which is recorded, and the call to the provider.
    defp admitted_while(key, id, change) do
      :ok = :sys.suspend(Budget)
      approve(key, id)
      test = self()

      :telemetry.attach(
        "after-intent",
        [:ex_os, :repo, :query],
        fn _, _, %{query: query}, _ ->
          # In the journal writer, which answers only when this is done.
          cond do
            query =~ ~s(UPDATE "executions") ->
              Process.put(:intent, true)

            query == "commit" and Process.delete(:intent) ->
              :telemetry.detach("after-intent")
              change.()
              send(test, :changed)

            true ->
              :ok
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("after-intent") end)
      :ok = :sys.resume(Budget)
      # The change can wait for the end of an approval.
      assert_receive :changed, 30_000
      ended(id)
    end

    for {name, change} <- [
          {"a changed policy",
           quote(do: fn -> grant(%{"instance_types" => ["virtual-machine"]}) end)},
          {"a withdrawn grant", quote(do: fn -> grant(%{}, %{"grants" => []}) end)},
          {"a withdrawn approver", quote(do: fn -> grant(%{}, %{"approvers" => []}) end)},
          {"a project closed by the baseline",
           quote(do: fn -> baseline(%{"grants" => [ExOS.GovernedFixture.grant()]}) end)},
          {"a withdrawn host entry", quote(do: fn -> allow_host([]) end)}
        ] do
      if name == "a withdrawn host entry", do: @tag(mode: :standalone)

      test "after #{name}, whether it came before the approval or after it", %{key: key} do
        scripted()
        [early, late] = for _ <- 1..2, do: waits(key)
        assert approved_while(key, late, unquote(change)) == "not_submitted"
        # The host's entry is no part of the decision, but of the admission after it.
        answer = decide(key, early, decision(early, "approve"))
        assert answer in [{:ok, "approve"}, {403, "approval_refused"}, {409, "plan_not_allowed"}]
        if answer == {:ok, "approve"}, do: assert(ended(early) == "not_submitted")
        assert entries("capability_intent") == []
        assert count(early) + count(late) == 0
        ends(key, late, "not_submitted", "not_permitted")
      end
    end

    test "after the approval expired before the admission", %{key: key} do
      scripted()
      expire_after(20_000)
      id = waits(key)
      assert approved_while(key, id, fn -> journal_expired(id) end) == "not_submitted"
      assert entries("capability_intent") == []
      assert count(id) == 0
      ends(key, id, "not_submitted", "expired")
    end

    test "if the baseline closes the project after approval but before dispatch", %{key: key} do
      scripted()
      id = waits(key)
      record_approval(id)
      baseline(%{"grants" => [ExOS.PolicyFixtures.grant(%{"namespaces" => ["builds"]})]})
      closed = policy()

      approve(key, id)
      ends(key, id, "not_submitted", "not_permitted")
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:submitted, _, _}

      assert [
               %{
                 "correlation_id" => ^id,
                 "policy" => ^closed,
                 "policy_layer" => "baseline",
                 "policy_reason" => "not_granted"
               }
             ] = entries("capability_denied")
    end

    test "after a change that only the transaction of the admission can see", %{key: key} do
      scripted()
      changed = waits(key)
      # In the writer's queue right before the admission.
      close = fn -> baseline(%{"grants" => []}) end
      assert admitting_while(key, changed, fn -> :ok end, close) == "not_submitted"
      # The transaction names the policy that it saw.
      closed = policy()

      assert [%{"correlation_id" => ^changed, "policy" => ^closed, "policy_layer" => "baseline"}] =
               entries("capability_denied")

      grant()

      expire_after(20_000)
      late = waits(key)
      expire = fn -> journal_expired(late) end
      assert admitting_while(key, late, fn -> :ok end, expire) == "not_submitted"

      assert entries("capability_intent") == []
      assert count(changed) + count(late) == 0
      ends(key, changed, "not_submitted", "not_permitted")
      ends(key, late, "not_submitted", "expired")
      assert Repo.get!(Approval, late).current_state == "expired"
    end

    @tag mode: :standalone
    test "after the host entry went away in the transaction of the admission", %{key: key} do
      scripted()
      id = waits(key)
      assert admitting_while(key, id, fn -> allow_host([]) end) == "not_submitted"
      assert entries("capability_intent") == []
      assert count(id) == 0
      ends(key, id, "not_submitted", "not_permitted")
    end

    # ExOS knows that nothing was sent, because there was no connection.
    test "to a provider that nobody can connect to", %{key: key} do
      provider = scripted()
      stop_follower()
      id = waits(key)
      stop_checking(provider.root)
      ProviderFixture.stop(provider.entry, provider.server)
      approve(key, id)
      assert ended(id) == "not_submitted"
      assert [%{"execution_id" => ^id}] = entries("capability_intent")
      ends(key, id, "not_submitted", "provider_unavailable")
      assert count(id) == 0
    end

    test "after the provider was disabled before the admission", %{key: key} do
      provider = scripted()
      id = waits(key)

      state =
        approved_while(key, id, fn ->
          File.rm!(Path.join(ProviderFixture.enabled(provider.root), "exos-incus.json"))
          until(fn -> Providers.status() == %{} end)
        end)

      assert state == "not_submitted"
      assert count(id) == 0
      ends(key, id, "not_submitted", "provider_unavailable")
    end

    test "after the provider was disabled between the admission and the call", %{key: key} do
      provider = scripted()
      id = waits(key)

      state =
        admitted_while(key, id, fn ->
          File.rm(Path.join(ProviderFixture.enabled(provider.root), "exos-incus.json"))
          until(fn -> Providers.status() == %{} end)
        end)

      assert state == "not_submitted"
      assert count(id) == 0
      ends(key, id, "not_submitted", "provider_unavailable")
    end

    @tag mode: :standalone
    test "after the host entry went away between the admission and the call", %{key: key} do
      scripted()
      id = waits(key)
      assert admitted_while(key, id, fn -> allow_host([]) end) == "not_submitted"
      assert count(id) == 0
      ends(key, id, "not_submitted", "not_permitted")
    end

    test "after the policy store disappears between admission and submission", %{key: key} do
      scripted()
      allow_host(["agents"])
      id = waits(key)
      {:ok, supervisor} = ExUnit.fetch_test_supervisor()
      stop = fn -> :ok = Supervisor.terminate_child(supervisor, Store) end
      assert admitted_while(key, id, stop) == "not_submitted"
      assert Store.mode() == nil
      assert [%{"execution_id" => ^id}] = entries("capability_intent")
      assert count(id) == 0
      ends(key, id, "not_submitted", "not_permitted")
    end

    test "after the approval expired between the admission and the call", %{key: key} do
      scripted()
      # By the clock, because a journal that is ahead of it stops the call for another reason.
      expire_after(10_000)
      id = waits(key)
      assert admitted_while(key, id, fn -> expired(id) end) == "not_submitted"
      assert [%{"execution_id" => ^id}] = entries("capability_intent")
      assert count(id) == 0
      ends(key, id, "not_submitted", "expired")
    end

    test "after an approval that did not come through the gateway", %{key: key} do
      scripted()
      id = waits(key)
      [{pid, _}] = Elixir.Registry.lookup(ExOS.Executions.Pending.Names, id)
      owner = %{gateway: "macus", principal: "owner", target: host_id()}
      owner = Map.put(owner, :scopes, ["approvals.decide", "incus.write"])
      assert {:error, _} = Approvals.decide(owner, :sys.get_state(pid).plan, :approve)
      assert Repo.get!(Approval, id).current_state == "pending"
      assert count(id) == 0
    end

    defp replace(provider) do
      ProviderFixture.stop(provider.entry, provider.server)
      entry = Map.put(provider.entry, "generation", "8")
      ProviderFixture.write(provider.root, "exos-incus", entry)
      ProviderFixture.run(entry)
      until(fn -> match?([%{generation: "8"}], Providers.bindings(host_id())) end)
    end

    # Give the first lookup the original registration and install its replacement
    # before the registry answers any further calls. The old socket still works.
    defp replace_after_lookup(state, writer) do
      send(writer, :ready)

      receive do
        {:"$gen_call", from, {:resolve, _, _} = lookup} ->
          {:reply, {:ok, binding, _} = reply, _} = Providers.handle_call(lookup, from, state)
          GenServer.reply(from, reply)

          put_in(
            state.providers[binding.provider].status,
            {:active, %{binding | generation: "8"}}
          )
      after
        3_000 -> state
      end
    end

    test "a replacement with the same descriptor cannot authorize the old plan", %{key: key} do
      provider = scripted()
      stop_checking(provider.root)
      body = create()
      id = waits(key, body)

      change =
        Task.async(fn ->
          assert_receive {:admitted, writer}, 5_000
          :sys.replace_state(Providers, &replace_after_lookup(&1, writer))
        end)

      stage =
        admitted_while(key, id, fn ->
          send(change.pid, {:admitted, self()})
          assert_receive :ready, 5_000
        end)

      Task.await(change)
      assert [%{generation: "8"}] = Providers.bindings(host_id())

      assert [%{"execution_id" => ^id, "provider" => %{"generation" => "7"}}] =
               entries("capability_intent")

      assert count(id) == 0
      assert stage == "not_submitted"
      ends(key, id, "not_submitted", "provider_unavailable")

      assert %{"execution_id" => ^id, "stage" => "not_submitted"} =
               json_response(submit(key, body), 202)

      assert count(id) == 0
    end

    test "to a provider that was replaced after the approval", %{key: key} do
      provider = scripted()
      id = waits(key)
      assert approved_while(key, id, fn -> replace(provider) end) == "not_submitted"
      assert count(id) == 0
    end

    test "to a provider that was replaced before the approval, which nobody can give", ctx do
      %{key: key} = ctx
      provider = scripted()
      id = waits(key)
      replace(provider)
      assert {409, _} = decide(key, id, decision(id, "approve"))
      assert entries("approval_decided") == []
      assert entries("capability_intent") == []
      assert count(id) == 0
    end

    test "after a denial, an expiry or a restart", %{key: key} do
      scripted()
      [denied, expired, lost] = for _ <- 1..3, do: waits(key)
      assert decide(key, denied, decision(denied, "deny")) == {:ok, "deny"}
      [{pid, _}] = Elixir.Registry.lookup(ExOS.Executions.Pending.Names, expired)
      send(pid, :expired)
      assert ended(expired) == "not_submitted"
      restart()
      ends(key, denied, "not_submitted", "approval_denied")
      ends(key, expired, "not_submitted", "expired")
      ends(key, lost, "not_submitted", "restarted")
      assert Enum.sum_by([denied, expired, lost], &count/1) == 0
      assert entries("capability_intent") == []
    end

    test "if the plan's effects cannot be judged", %{key: key} do
      provider = scripted()

      for effects <- [
            Map.delete(effects(), "networks"),
            Map.put(effects(), "config", [%{"key" => "limits.cpu"}]),
            Map.put(effects(), "devices", [%{"name" => "x"}]),
            Map.put(effects(), "image", "web"),
            Map.put(effects(), "project", "builds"),
            nil
          ] do
        script(provider, :effects, effects)
        script(provider, :plan, fn {200, plan} -> {200, Map.put(plan, "preview", %{})} end)
        receipt = json_response(submit(key, create()), 202)
        assert %{"stage" => "not_submitted", "reason" => "provider_unavailable"} = receipt
      end

      assert entries("approval_requested") == []
      refute_received {:submitted, _, _}
    end

    test "if the provider refuses the plan or is not there", %{key: key} do
      provider = scripted()
      script(provider, :plan, fn _ -> error(422, "plan_refused") end)
      receipt = json_response(submit(key, create()), 202)
      assert %{"stage" => "not_submitted", "reason" => "plan_refused"} = receipt
      script(provider, :plan, fn _ -> error(503, "busy") end)
      receipt = json_response(submit(key, create()), 202)
      assert %{"stage" => "not_submitted", "reason" => "provider_unavailable"} = receipt
      ProviderFixture.stop(provider.entry, provider.server)
      inactive()
      refused(submit(key, create()), 403, "execution_forbidden")
      refute_received {:submitted, _, _}
    end

    test "with a held plan but no approved request", %{key: key} do
      scripted()
      id = waits(key)
      [{pid, _}] = Elixir.Registry.lookup(ExOS.Executions.Pending.Names, id)
      %{caller: caller, step: step, resolved: resolved} = :sys.get_state(pid)

      for invalid <- [id, ExOS.UUIDv7.generate()] do
        assert {:error, %{code: :approval_required}} =
                 Dispatcher.dispatch_approved(caller, step, invalid, resolved)
      end

      assert Repo.get!(Approval, id).current_state == "pending"
      assert entries("capability_intent") == []
      refute_received {:planned, _}
      refute_received {:submitted, _, _}
    end

    test "by a local caller, who has no recorded execution", %{key: key} do
      scripted()

      a = %{
        gateway: "macus",
        principal: "agent:claude",
        target: host_id(),
        scopes: ["incus.write"]
      }

      input = %{"project" => "agents", "name" => "web"}
      assert {:error, %{code: :unavailable}} = Dispatcher.dry_run(a, operation(), "1", input)
      id = waits(key)
      assert {:error, _} = Dispatcher.dispatch(a, operation(), "1", input, id)
      step = %{step_id: "create", operation_id: operation(), contract_version: "1", input: input}
      assert {:error, _} = Dispatcher.dispatch_approved(a, step, id, nil)
      assert count(id) == 0
      assert Repo.get!(Approval, id).current_state == "pending"
    end
  end

  test "restricted settings are named to the provider as the approver saw them", %{key: key} do
    provider = scripted()
    keys = ["limits.cpu", "security.nesting"]
    grant(%{"config_keys" => keys, "device_types" => ["disk", "proxy"], "host_paths" => ["/srv"]})

    effects =
      Map.merge(effects(), %{
        "config" => [
          %{"key" => "limits.cpu", "restricted" => false},
          %{"key" => "security.nesting", "restricted" => true}
        ],
        "devices" => [
          %{"name" => "root", "type" => "disk", "host_path" => nil, "restricted" => false},
          %{"name" => "data", "type" => "disk", "host_path" => "/srv", "restricted" => true}
        ]
      })

    script(provider, :effects, effects)
    id = waits(key)
    approve(key, id)
    assert_receive {:submitted, body, _}, 2_000

    assert body["restricted"] == [
             %{"kind" => "config", "name" => "security.nesting"},
             %{"kind" => "device", "name" => "data"}
           ]
  end

  test "repeated and concurrent deliveries and approvals submit once", %{key: key} do
    scripted()
    body = create()
    admitted = for _ <- 1..4, do: admitted(key, body)
    tasks = for a <- admitted, do: Task.async(fn -> ExOS.Executions.submit(a, body) end)
    ids = for {:ok, %{id: id}} <- Task.await_many(tasks), uniq: true, do: id
    assert [id] = ids

    answers =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> decide(key, id, decision(id, "approve")) end) end)
      |> Task.await_many()

    assert Enum.uniq(answers) == [{:ok, "approve"}]
    reaches(id, "running", native())
    assert json_response(submit(key, body), 202)["execution_id"] == id
    assert count(id) == 1
    assert length(entries("capability_intent")) == 1
  end

  test "a create in a project of the baseline needs no entry of the host", %{key: key} do
    provider = scripted()
    assert Application.fetch_env(:exos, Governance) == :error
    id = waits(key)
    approve(key, id)
    assert_receive {:submitted, %{"execution_id" => ^id}, _}, 2_000
    reaches(id, "running", native())
    progress(provider, id, completed())
    ends(key, id, "succeeded")

    # An entry does not open a project that the baseline does not have.
    allow_host(["builds"])
    other = create(%{"project" => "builds", "name" => "web"})
    refused(submit(key, other), 403, "execution_forbidden")
    refute_received {:planned, _}
    waits(key)
  end

  describe "a host without an entry for the create" do
    setup do
      Application.delete_env(:exos, Governance)
      :ok
    end

    @tag mode: :standalone
    test "refuses it as it refuses an operation that does not exist", %{key: key} do
      unknown = create(%{"project" => "agents", "name" => "web"}, %{"operation_id" => "no_such"})
      without = refused(submit(key, create()), 403, "execution_forbidden")
      scripted()
      # The policy and the provider alone open nothing.
      assert refused(submit(key, create()), 403, "execution_forbidden") == without
      assert refused(submit(key, unknown), 403, "execution_forbidden") == without
      assert Repo.aggregate(Execution, :count) == 0
      refute_received {:planned, _}
      refute_received {:submitted, _, _}

      agent = %{"principal" => "agent:claude", "scopes" => ["incus.write"]}
      listed = json_response(signed(key, "GET", "/catalog", nil, agent), 200)
      assert listed["operations"] == []
    end

    @tag mode: :standalone
    test "does not open it with an entry of the old kind", %{key: key} do
      scripted()
      input = %{"project" => "agents", "name" => "web"}
      caller = {"macus", "agent:claude", host_id()}
      step = {operation(), "1", input}
      Application.put_env(:exos, ExOS.Executions, %{caller => %{read_own: true, submit: [step]}})
      requester = {"macus", "agent:claude", host_id(), operation(), "1"}
      grant = %{permissions: ["incus.write"], resources: [%{"project" => "agents"}]}
      Application.put_env(:exos, Dispatcher, %{requester => [grant]})
      refused(submit(key, create()), 403, "execution_forbidden")
      assert Repo.aggregate(Execution, :count) == 0
      refute_received {:planned, _}
      refute_received {:submitted, _, _}
    end
  end

  test "the catalog has the create exactly for those who may ask for it", %{key: key} do
    provider = scripted()
    agent = %{"principal" => "agent:claude", "scopes" => ["incus.write"]}
    listed = fn claims -> json_response(signed(key, "GET", "/catalog", nil, claims), 200) end
    operations = fn claims -> for o <- listed.(claims)["operations"], do: o["operation_id"] end
    assert operations.(agent) == [operation()]
    search = %{"query" => "create an instance", "nonce" => nonce()}
    found = json_response(signed(key, "POST", "/catalog/search", search, agent), 200)
    assert [%{"operation_id" => "incus_instance_create"} = shown] = found["results"]

    assert %{
             "contract_version" => "1",
             "effects" => "destructive",
             "approval" => "required",
             "governed" => true,
             "resource_fields" => ["project"],
             "input_schema" => %{"required" => ["name"]}
           } = shown

    assert operations.(%{agent | "scopes" => ["incus.read"]}) == []
    assert operations.(%{agent | "principal" => "agent:pi"}) == []
    baseline(%{"grants" => []})
    assert operations.(agent) == []
    grant()
    assert operations.(agent) == [operation()]
    grant(%{}, %{"grants" => []})
    assert operations.(agent) == []
    grant()
    ProviderFixture.stop(provider.entry, provider.server)
    inactive()
    assert operations.(agent) == []
  end

  @tag mode: :enrolled
  test "the catalog has the create only with the entry that the mode needs", %{key: key} do
    scripted()
    agent = %{"principal" => "agent:claude", "scopes" => ["incus.write"]}
    listed = fn -> json_response(signed(key, "GET", "/catalog", nil, agent), 200) end
    assert [%{"operation_id" => "incus_instance_create"}] = listed.()["operations"]
    allow_host([])
    assert listed.()["operations"] == []
  end

  test "a missing project is asked for, and a wrong input or version is refused", %{key: key} do
    scripted()
    error = refused(submit(key, create(%{"name" => "web"})), 400, "project_required")
    assert error["projects"] == ["agents"]
    refused(submit(key, create(%{"project" => "agents"})), 400, "invalid_input")
    other = create(%{"project" => "builds", "name" => "web"})
    refused(submit(key, other), 403, "execution_forbidden")
    version = create(%{"project" => "agents", "name" => "web"}, %{"contract_version" => "2"})
    refused(submit(key, version), 403, "execution_forbidden")
    refute_received {:planned, _}
    assert {:error, _} = Registry.register(Governance)
  end
end
