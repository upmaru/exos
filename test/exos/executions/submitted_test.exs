defmodule ExOS.Executions.SubmittedTest do
  @moduledoc """
  What a provider says about a write that it may have got, from the answer to the
  submission to a receipt that comes much later. Nothing in ExOS submits yet, so
  `submitted/1` does here what will come after the admission.
  """
  use ExOS.DataCase

  import ExOS.GovernedWriteCase, only: [entries: 1, restart: 0]
  import ExOS.JournalFixtures, only: [unwritable: 1]
  import ExOS.ScriptedProvider

  alias ExOS.Capability.Audit
  alias ExOS.Executions.{Execution, Submitted}
  alias ExOS.Gateway.Keys
  alias ExOS.{Journal, JournalFixtures, ProviderFixture}
  alias ExOS.Journal.{Entry, Replay}
  alias ExOS.Providers.Writes

  setup do
    provision_reader()
    previous = Application.fetch_env(:exos, Audit)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:exos, Audit, value)
        :error -> Application.delete_env(:exos, Audit)
      end
    end)
  end

  # Plans a create, records its intent, submits it once and records the answer.
  defp submitted(name \\ "web", planned \\ fn -> :ok end) do
    {:ok, {_, write}} = Writes.resolve(host_id(), operation())
    input = %{"project" => "agents", "name" => name}
    {:ok, _, _, held} = Writes.plan(write, input, 1_000)
    assert_received {:planned, _}
    planned.()

    submit_by = Writes.submit_by()
    id = JournalFixtures.admitted_create(Writes.evidence(write, submit_by))
    step = %{execution_id: id, step_id: "create", policy: "sha256:1", submit_by: submit_by}
    answer = Writes.submit(held, step)
    Submitted.record(open_intent(id), answer, System.os_time(:millisecond))
    id
  end

  defp count(id) do
    receive do
      {:submitted, %{"execution_id" => ^id}, _} -> 1 + count(id)
    after
      0 -> 0
    end
  end

  # The end of a write, with a journal that still leads to it.
  defp ends(id, stage, reason \\ nil) do
    until(fn -> Repo.get!(Execution, id).current_state != "running" end)
    assert %{current_state: ^stage, reason: ^reason} = Repo.get!(Execution, id)
    assert {:ok, _} = Replay.verify()
  end

  defp open_intent(id) do
    open = Submitted.intents(Submitted.open())
    [intent] = for i <- open, Journal.metadata(i)["execution_id"] == id, do: i
    intent
  end

  # The provider is away for longer than ExOS waits for the end.
  defp given_up(native) do
    id = submitted()
    reaches(id, "running", native)
    intent = open_intent(id)
    late = %{intent | recorded_at: System.os_time(:millisecond) - :timer.hours(30)}
    assert Submitted.record(late, :unknown, 0) == :ended
    ends(id, "indeterminate")
    assert Submitted.open() == []
    assert [^intent] = Submitted.unresolved(0, 10)
    assert Submitted.unresolved(intent.sequence, 10) == []
    {id, intent}
  end

  # None, a malformed one and the one of other work.
  defp other_references, do: [nil, %{"operation_id" => "a b"}, %{"operation_id" => "other"}]

  # The kinds and codes of its entries.
  defp journal(id) do
    for e <- Repo.all(from e in Entry, order_by: e.sequence),
        %{"execution_id" => ^id} = m <- [Journal.metadata(e)],
        do: {e.kind, m["code"]}
  end

  describe "the answer to a submission" do
    # Nothing was submitted, and the provider says so.
    for {kind, status, reason} <- [
          {"guard_mismatch", 409, "provider_refused"},
          {"binding_mismatch", 409, "provider_refused"},
          {"plan_not_admitted", 409, "provider_refused"},
          {"plan_refused", 422, "provider_refused"},
          {"busy", 503, "provider_unavailable"},
          {"deadline_exceeded", 504, "provider_unavailable"},
          {"provider_failed", 500, "provider_unavailable"}
        ] do
      test "#{kind} ends the write as not_submitted" do
        provider = scripted()
        script(provider, :submit, fn _ -> error(unquote(status), unquote(kind)) end)
        id = submitted()
        ends(id, "not_submitted", unquote(reason))
        assert count(id) == 1
        assert List.last(journal(id)) == {"capability_outcome", "revoked"}
      end
    end

    test "not_submitted in the receipt ends it in the same way" do
      provider = scripted()

      answer =
        &{200, %{"receipt" => Map.merge(&1, %{"stage" => "not_submitted", "native_ref" => nil})}}

      script(provider, :submit, answer)
      stop_follower()
      id = submitted()
      ends(id, "not_submitted", "provider_refused")
      assert count(id) == 1
    end

    test "indeterminate in the receipt leaves the end open" do
      provider = scripted()
      script(provider, :submit, &{200, %{"receipt" => Map.put(&1, "stage", "indeterminate")}})
      stop_follower()
      id = submitted()
      ends(id, "indeterminate")
      assert count(id) == 1
    end

    test "not_submitted with an operation of the backend is a contradiction" do
      provider = scripted()
      script(provider, :submit, &{200, %{"receipt" => Map.put(&1, "stage", "not_submitted")}})
      stop_follower()
      id = submitted()
      ends(id, "indeterminate")
    end

    # Something may have been submitted, so only the receipt counts.
    for {name, answer} <- [
          {"outcome_unknown", quote(do: fn _ -> error(500, "outcome_unknown") end)},
          {"receipt_conflict", quote(do: fn _ -> error(409, "receipt_conflict") end)},
          {"an unknown error", quote(do: fn _ -> error(500, "surprise") end)},
          {"the error of a read", quote(do: fn _ -> error(422, "read_refused") end)},
          {"a lost connection", quote(do: fn _ -> exit(:shutdown) end)},
          {"no receipt", quote(do: fn _ -> {200, %{"other" => 1}} end)},
          {"the receipt of another step",
           quote(
             do: &{200, %{"receipt" => Map.merge(&1, %{"stage" => "completed", "id" => "x"})}}
           )},
          {"the receipt of another target",
           quote(
             do: &{200, %{"receipt" => Map.merge(&1, %{"stage" => "completed", "target" => "x"})}}
           )},
          {"another plan",
           quote(
             do:
               &{200,
                %{"receipt" => Map.merge(&1, %{"stage" => "indeterminate", "plan_digest" => "x"})}}
           )}
        ] do
      test "#{name} leaves it running until the receipt says more" do
        provider = scripted()
        script(provider, :submit, unquote(answer))
        stop_follower()
        id = submitted()
        assert %{current_state: "running", native_operation_id: nil} = Repo.get!(Execution, id)

        start_follower(provider.root)
        reaches(id, "running", native())
        progress(provider, id, completed())
        ends(id, "succeeded")
        assert count(id) == 1
      end
    end
  end

  # ExOS knows that nothing was sent, because there was no connection.
  test "a provider that nobody can connect to got nothing" do
    provider = scripted()
    stop_checking(provider.root)
    stop_follower()
    id = submitted("web", fn -> ProviderFixture.stop(provider.entry, provider.server) end)
    ends(id, "not_submitted", "provider_unavailable")
    assert count(id) == 0
  end

  describe "a write that a provider may have got" do
    setup do
      {:ok, provider: scripted()}
    end

    test "goes on after a restart of ExOS, which submits nothing", ctx do
      %{provider: provider} = ctx
      id = submitted()
      reaches(id, "running", native())
      stop_follower()
      restart()
      assert Repo.get!(Execution, id).current_state == "running"
      progress(provider, id, completed())
      start_follower(provider.root)
      ends(id, "succeeded")
      assert count(id) == 1
    end

    test "keeps running while its provider is away, and ends afterwards", ctx do
      %{provider: provider} = ctx
      id = submitted()
      reaches(id, "running", native())
      ProviderFixture.stop(provider.entry, provider.server)
      inactive()
      assert Submitted.follow(open_intent(id), 100) == :open
      # A new start has another guard, which makes no difference for a receipt.
      script(provider, :guard, "guard-2")
      progress(provider, id, completed())
      serve(provider)
      ends(id, "succeeded")
      assert count(id) == 1
    end

    test "is also followed after its provider got a new generation", ctx do
      %{provider: provider} = ctx
      id = submitted()
      reaches(id, "running", native())
      binding = %{provider: "exos-incus", target: host_id(), id: Writes.receipt_id(id, "create")}
      assert {:receipt, %{"generation" => "7"}} = Writes.receipt(binding, 1_000)
      assert Writes.receipt(%{binding | provider: "other"}, 1_000) == :unknown
      progress(provider, id, completed())
      ends(id, "succeeded")
    end

    test "is indeterminate without a receipt, but only after the time to submit", ctx do
      %{provider: provider} = ctx
      stop_follower()
      script(provider, :submit, fn _ -> exit(:shutdown) end)
      id = submitted()
      assert Repo.get!(Execution, id).current_state == "running"
      forget(provider)
      intent = open_intent(id)
      %{"provider" => %{"submit_by" => by}} = Journal.metadata(intent)
      assert Submitted.follow(intent, 1_000) == :open
      assert Submitted.record(intent, :not_found, by) == :open
      assert Submitted.record(intent, :not_found, by + 1) == :ended
      ends(id, "indeterminate")
      assert count(id) == 1
    end

    test "is indeterminate if nobody could say more for a day" do
      stop_follower()
      id = submitted()
      reaches(id, "running", native())
      intent = open_intent(id)
      day = :timer.hours(24)
      late = %{intent | recorded_at: System.os_time(:millisecond) - day + 60_000}
      assert Submitted.record(late, :unknown, 0) == :open
      late = %{intent | recorded_at: System.os_time(:millisecond) - day - 1}
      assert Submitted.record(late, :unknown, 0) == :ended
      ends(id, "indeterminate")
      assert Repo.get!(Execution, id).native_operation_id == native()
    end

    test "has one entry for each stage, however many answers say the same", ctx do
      %{provider: provider} = ctx
      stop_follower()
      id = submitted()
      reaches(id, "running", native())
      intent = open_intent(id)
      before = Repo.aggregate(Entry, :count)
      for _ <- 1..3, do: assert(Submitted.follow(intent, 1_000) == :open)
      assert Repo.aggregate(Entry, :count) == before

      # The end of another operation is not the end of this one.
      progress(provider, id, Map.put(completed(), "native_ref", %{"operation_id" => "other"}))
      assert Submitted.follow(intent, 1_000) == :open
      assert Repo.aggregate(Entry, :count) == before

      progress(provider, id, completed())
      asked = for _ <- 1..8, do: Task.async(fn -> Submitted.follow(intent, 1_000) end)
      assert Enum.uniq(Task.await_many(asked)) == [:ended]
      assert Repo.aggregate(Entry, :count) == before + 1
      # A later answer changes nothing either.
      assert Submitted.record(intent, {:void, "provider_refused"}, 0) == :ended
      ends(id, "succeeded")
      assert Repo.get!(Execution, id).native_operation_id == native()
    end

    test "names no operation whose ID has another form", ctx do
      %{provider: provider} = ctx
      stop_follower()

      script(provider, :submit, fn receipt ->
        {200, %{"receipt" => Map.put(receipt, "native_ref", %{"operation_id" => "a b"})}}
      end)

      id = submitted()
      assert Repo.get!(Execution, id).current_state == "running"
      assert entries("capability_accepted") == []

      for bad <- ["<script>", String.duplicate("a", 129), "", 7, %{"a" => 1}, <<27, "[2J">>] do
        progress(provider, id, %{"native_ref" => %{"operation_id" => bad}})
        assert Submitted.follow(open_intent(id), 1_000) == :open
      end

      assert entries("capability_accepted") == []
      progress(provider, id, Map.put(completed(), "native_ref", %{"operation_id" => "a/b"}))
      assert Submitted.follow(open_intent(id), 1_000) == :ended
      ends(id, "succeeded")
      assert Repo.get!(Execution, id).native_operation_id == nil
    end

    # It took a receipt without the operation for the end of the one that it knew.
    for {state, setup} <- [
          {"running", quote(do: fn -> submitted() end)},
          {"indeterminate", quote(do: fn -> native() |> given_up() |> elem(0) end)}
        ],
        {status, stage} <- [{"completed", "succeeded"}, {"failed", "failed"}] do
      test "that is #{state} ends as #{stage} only with the receipt of its operation", ctx do
        %{provider: provider} = ctx
        stop_follower()
        id = unquote(setup).()
        reaches(id, unquote(state), native())

        [intent] =
          Submitted.open() |> Submitted.intents() |> Kernel.++(Submitted.unresolved(0, 9))

        before = Repo.aggregate(Entry, :count)
        done = completed(unquote(status))

        for ref <- other_references(),
            changes <- [done, %{"stage" => "indeterminate"}, %{"stage" => "not_submitted"}] do
          progress(provider, id, Map.put(changes, "native_ref", ref))
          assert Submitted.follow(intent, 1_000) == :open
          # It is still asked for, and the journal has no word about it.
          assert %{current_state: unquote(state)} = Repo.get!(Execution, id)
          assert [^intent] = Submitted.intents(Submitted.open()) ++ Submitted.unresolved(0, 9)
          assert Repo.aggregate(Entry, :count) == before
        end

        progress(provider, id, done)
        asked = for _ <- 1..4, do: Task.async(fn -> Submitted.follow(intent, 1_000) end)
        assert Enum.uniq(Task.await_many(asked)) == [:ended]
        assert Repo.aggregate(Entry, :count) == before + 1
        ends(id, unquote(stage))
        assert Repo.get!(Execution, id).native_operation_id == native()
        assert count(id) == 1
        assert {:ok, _} = Replay.rebuild()
      end
    end

    # The follower was faster, so the journal knows the operation when the answer comes.
    test "is not ended by a direct answer without its operation", ctx do
      %{provider: provider} = ctx

      for {ref, n} <- Enum.with_index(other_references()) do
        script(provider, :submit, fn %{"execution_id" => id} = receipt ->
          reaches(id, "running", native())
          {200, %{"receipt" => Map.merge(receipt, Map.put(completed(), "native_ref", ref))}}
        end)

        id = submitted("web-#{n}")
        assert %{current_state: "running"} = Repo.get!(Execution, id)
        progress(provider, id, completed())
        ends(id, "succeeded")
        assert count(id) == 1
      end
    end

    test "ends without an operation if none was ever recorded", ctx do
      %{provider: provider} = ctx
      stop_follower()

      for {status, stage} <- [{"completed", "succeeded"}, {"failed", "failed"}] do
        done = Map.put(completed(status), "native_ref", nil)
        script(provider, :submit, &{200, %{"receipt" => Map.merge(&1, done)}})
        id = submitted("at-once-" <> status)
        ends(id, stage)
        assert Repo.get!(Execution, id).native_operation_id == nil
        assert count(id) == 1
      end
    end

    test "is never called not_submitted after its backend took it" do
      stop_follower()
      id = submitted()
      reaches(id, "running", native())
      assert Submitted.record(open_intent(id), {:void, "provider_refused"}, 0) == :ended
      ends(id, "indeterminate")
    end

    test "ends also if its result cannot be sealed", ctx do
      %{provider: provider} = ctx
      stop_follower()
      id = submitted()
      reaches(id, "running", native())
      progress(provider, id, completed())
      {:ok, seed} = Keys.current()
      :ok = Keys.put(%{seed | reader: nil})
      assert Submitted.follow(open_intent(id), 1_000) == :ended
      :ok = Keys.put(seed)
      assert %{"withheld" => "reader_key_unavailable"} = List.last(entries("capability_outcome"))
      ends(id, "succeeded")
    end

    test "is asked for again if the journal could not record the answer", ctx do
      %{provider: provider} = ctx
      stop_follower()
      id = submitted()
      reaches(id, "running", native())
      progress(provider, id, completed())
      intent = open_intent(id)
      assert {:error, _} = unwritable(fn -> Submitted.follow(intent, 1_000) end)
      assert Repo.get!(Execution, id).current_state == "running"
      start_follower(provider.root)
      ends(id, "succeeded")
      assert count(id) == 1
    end
  end

  describe "an indeterminate write" do
    setup do
      provider = scripted()
      stop_follower()
      {:ok, provider: provider}
    end

    defp receipt(id) do
      from = %{provider: "exos-incus", target: host_id(), id: Writes.receipt_id(id, "create")}
      Writes.receipt(from, 1_000)
    end

    for {status, stage, code} <- [
          {"completed", "succeeded", "ok"},
          {"failed", "failed", "failed"}
        ] do
      test "is #{stage} once its provider is back with the receipt", ctx do
        %{provider: provider} = ctx
        {id, _} = given_up(native())
        lost = Repo.get_by!(Entry, kind: "capability_outcome")
        progress(provider, id, completed(unquote(status)))
        # Also in a runtime that has never seen this write.
        restart()
        start_follower(provider.root, late_interval: 20)
        reaches(id, unquote(stage))
        ends(id, unquote(stage))
        assert Repo.get!(Execution, id).native_operation_id == native()
        assert count(id) == 1
        assert Submitted.unresolved(0, 10) == []

        assert [_, _, _, _, _, {"capability_outcome", "indeterminate"}, last] = journal(id)
        assert last == {"capability_reconciled", unquote(code)}
        entry = Repo.get_by!(Entry, kind: "capability_reconciled")
        assert Journal.metadata(entry)["outcome_sequence"] == lost.sequence
        assert Jason.decode!(open_content(entry))["status"] == unquote(status)

        operator = {"macus", "owner", host_id()}
        Application.put_env(:exos, Audit, %{operator => ["journal.read"]})
        caller = %{gateway: "macus", principal: "owner", target: host_id()}
        caller = Map.put(caller, :scopes, ["journal.read"])
        assert {:ok, history} = Audit.lookup(caller, id)
        assert List.last(history).kind == "capability_reconciled"
        assert length(history) == 5

        before = Repo.get!(Execution, id)
        assert {:ok, _} = Replay.rebuild()
        assert Repo.get!(Execution, id) == before
      end
    end

    test "is not_submitted once its receipt says that nothing happened", ctx do
      %{provider: provider} = ctx
      script(provider, :submit, fn _ -> exit(:shutdown) end)
      {id, _} = given_up(nil)
      progress(provider, id, %{"stage" => "not_submitted", "native_ref" => nil})
      [intent] = Submitted.unresolved(0, 10)
      assert Submitted.follow(intent, 1_000) == :ended
      ends(id, "not_submitted", "provider_refused")
      assert count(id) == 1
      assert {:ok, _} = Replay.rebuild()
    end

    test "stays so without evidence about this very step", ctx do
      %{provider: provider} = ctx
      {id, intent} = given_up(native())
      %{journal_sequence: sequence} = Repo.get!(Execution, id)
      {:receipt, receipt} = receipt(id)
      done = Map.merge(receipt, completed())

      for answer <- [
            :unknown,
            :not_found,
            {:void, "provider_refused"},
            {:receipt, receipt},
            {:receipt, Map.put(receipt, "stage", "indeterminate")},
            {:receipt, Map.merge(receipt, %{"stage" => "not_submitted", "native_ref" => nil})},
            {:receipt, Map.put(done, "generation", "8")},
            {:receipt, Map.put(done, "target", "other")},
            {:receipt, Map.put(done, "execution_id", Ecto.UUID.generate())},
            {:receipt, Map.put(done, "id", "sha256:other")},
            {:receipt, Map.put(done, "native_ref", nil)},
            {:receipt, Map.put(done, "native_ref", %{"operation_id" => "a b"})},
            {:receipt, Map.put(done, "native_ref", %{"operation_id" => "other"})}
          ] do
        # The journal has nothing to refuse, because nothing is written.
        answered = Submitted.record(intent, answer, System.os_time(:millisecond) + 120_000)
        refute match?({:error, _}, answered)
        assert %{journal_sequence: ^sequence} = Repo.get!(Execution, id)
      end

      # A provider that lost its records has nothing to say, and gets nothing to do.
      forget(provider)
      start_follower(provider.root, late_interval: 20)
      Process.sleep(200)
      ends(id, "indeterminate")
      assert count(id) == 1
      assert entries("capability_reconciled") == []
    end

    test "is corrected once, however many answers come", ctx do
      %{provider: provider} = ctx
      {id, intent} = given_up(native())
      progress(provider, id, completed())
      before = Repo.aggregate(Entry, :count)
      asked = for _ <- 1..8, do: Task.async(fn -> Submitted.follow(intent, 1_000) end)
      assert Enum.uniq(Task.await_many(asked)) == [:ended]
      assert Repo.aggregate(Entry, :count) == before + 1
      progress(provider, id, completed("failed"))
      assert Submitted.follow(intent, 1_000) == :ended
      assert Repo.aggregate(Entry, :count) == before + 1
      ends(id, "succeeded")
    end
  end

  # More than any limit of the follower. All but the newest have no answer.
  test "a write is asked for however many older ones are open" do
    provider = scripted()
    stop_follower()
    id = submitted()
    %{"provider" => evidence} = Journal.metadata(open_intent(id))
    # They stay open for the whole test.
    evidence = Map.update!(evidence, "submit_by", &(&1 + :timer.minutes(10)))
    older = JournalFixtures.admitted_creates(600, %{"provider" => evidence})
    newest = submitted("newest")
    assert length(Submitted.open()) == 602
    progress(provider, newest, completed())
    start_follower(provider.root, interval: 1)
    until(fn -> Repo.get!(Execution, newest).current_state == "succeeded" end, 3_000)
    assert Repo.get!(Execution, hd(older)).current_state == "running"
    assert count(newest) == 1
  end

  test "indeterminate writes are asked for each time, also if they are just as many" do
    provider = scripted()
    stop_follower()
    script(provider, :submit, &{200, %{"receipt" => Map.put(&1, "stage", "indeterminate")}})
    ids = for n <- 1..4, do: submitted("web-#{n}")
    for id <- ids, do: progress(provider, id, %{"stage" => "indeterminate"})
    receipts = ids |> Enum.map(&Writes.receipt_id(&1, "create")) |> Enum.sort()
    follower = start_follower(provider.root, late_interval: :timer.hours(1))

    for _ <- 1..3 do
      send(follower, :late)
      asked = for _ <- 1..4, do: elem(assert_receive({:asked, _}, 5_000), 1)
      assert Enum.sort(asked) == receipts
      until(fn -> :sys.get_state(follower).running == %{} end)
      refute_received {:asked, _}
    end
  end

  test "all indeterminate writes are asked for in turn" do
    provider = scripted()
    stop_follower()
    script(provider, :submit, &{200, %{"receipt" => Map.put(&1, "stage", "indeterminate")}})

    ids =
      for n <- 1..6 do
        id = submitted("web-#{n}")
        assert Repo.get!(Execution, id).current_state == "indeterminate"
        id
      end

    # Four are asked for at a time, and the first ones never have an answer.
    for id <- Enum.take(ids, -2), do: progress(provider, id, completed())
    for id <- Enum.take(ids, 4), do: progress(provider, id, %{"stage" => "indeterminate"})
    start_follower(provider.root, late_interval: 20)
    for id <- Enum.take(ids, -2), do: reaches(id, "succeeded")
    for id <- Enum.take(ids, 4), do: progress(provider, id, completed())
    for id <- ids, do: reaches(id, "succeeded")
    for id <- ids, do: assert(count(id) == 1)
  end
end
