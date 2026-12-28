defmodule ExOS.LifecycleTest do
  use ExOS.DataCase
  alias ExOS.{Admission, Journal, Lifecycle}
  alias ExOS.Journal.{AssertionUse, Entry, Writer}

  # A small graph exercises the real Eventful and writer path without adding
  # a production record ahead of its owning feature.
  defmodule Step do
    use ExOS.Schema
    use Eventful.Transitable
    import Ecto.Changeset

    __MODULE__.Steps |> governs(:current_state, on: __MODULE__.Event, lock: :lock_version)

    schema "steps" do
      field :current_state, :string, default: "pending"
      field :lock_version, :integer, default: 1
      field :input, :string
    end

    defmodule Event do
      use Eventful,
        parent: {:resource, Step},
        actor: {:actor, ExOS.Lifecycle.Actor}

      handle(:steps, using: Step.Steps)
    end

    defmodule Steps do
      use Eventful.Transition, repo: ExOS.Repo
      @behaviour Eventful.Handler

      Step
      |> transition([from: "pending", to: "pending", via: "revise"], fn changes ->
        transit(changes)
      end)

      Step
      |> transition([from: "pending", to: "running", via: "dispatch"], fn changes ->
        transit(changes)
      end)

      Step
      |> transition([from: "pending", to: "skipped", via: "skip"], fn changes ->
        transit(changes, __MODULE__)
      end)
    end
  end

  setup do
    Repo.query!(
      "CREATE TABLE steps (id TEXT PRIMARY KEY, current_state TEXT, lock_version INTEGER, input TEXT) STRICT"
    )

    {public, private} = keypair()
    step = Repo.insert!(%Step{input: "never log this"})
    %{step: step, seed: seed(public), signing: private}
  end

  defp admit(ctx, key) do
    request = signed_request(claims(%{"principal" => key}), ctx.signing)
    Admission.admit(request, seed: ctx.seed)
  end

  test "nobody is admitted or journaled under the name of ExOS itself", ctx do
    assert {:error, %{code: :request_mismatch}} = admit(ctx, "system:exos")
    {:ok, %{assertion: assertion}} = admit(ctx, "agent:pi")
    forged = %{assertion | principal: "system:exos", id: "another-assertion-id"}
    assert Journal.admit(forged, %{}, []) == {:error, :journal_unavailable}
    assert Repo.aggregate(AssertionUse, :count) == 1
    assert Journal.verify_chain() == {:ok, 2}
  end

  test "a failed admission append leaves no claim", ctx do
    abort_append("routed_request")
    assert {:error, %{code: :journal_unavailable}} = admit(ctx, "agent:pi")
    assert Repo.aggregate(AssertionUse, :count) == 0
    assert Journal.verify_chain() == {:ok, 0}
  end

  test "a transition has the signed actor and one minimal chained entry, and nothing else",
       ctx do
    assert {:ok, caller} = admit(ctx, "agent:pi")
    before = counts()
    assert {:ok, step} = Lifecycle.transition(ctx.step, caller, "dispatch")
    assert step.current_state == "running"
    assert step.lock_version == 2
    assert Repo.reload!(step) == step
    entry = Repo.get_by!(Entry, kind: "transition")
    assert entry.principal == "agent:pi"
    assert entry.gateway == caller.assertion.gateway
    assert entry.target == caller.assertion.target

    assert Journal.metadata(entry) == %{
             "record_type" => "steps",
             "record_id" => step.id,
             "name" => "dispatch",
             "from" => "pending",
             "to" => "running"
           }

    assert Journal.verify_chain() == {:ok, 2}
    assert counts() == Map.update!(before, "journal_entries", &(&1 + 1))
  end

  test "cannot substitute a different principal or use an arbitrary caller", ctx do
    {:ok, caller} = admit(ctx, "agent:pi")
    {:ok, _} = admit(ctx, "owner")
    forged = put_in(caller.assertion.principal, "owner")

    for actor <- [forged, "owner", %{"principal" => "owner"}] do
      assert {:error, :invalid_actor} = Lifecycle.transition(ctx.step, actor, "dispatch")
    end

    unchanged(ctx.step, 2)
  end

  test "an invalid event or an unavailable journal cannot move the record", ctx do
    assert {:error, :invalid_transition} = Lifecycle.transition(ctx.step, :system, "unknown")
    unchanged(ctx.step, 0)
    abort_append("transition")
    assert {:error, :journal_unavailable} = Lifecycle.transition(ctx.step, :system, "dispatch")
    unchanged(ctx.step, 0)
  end

  test "an ignored insert into the journal rolls back the transition", ctx do
    Repo.query!(
      "CREATE TRIGGER skip BEFORE INSERT ON journal_entries BEGIN SELECT RAISE(IGNORE); END"
    )

    assert {:error, :journal_unavailable} = Lifecycle.transition(ctx.step, :system, "dispatch")
    unchanged(ctx.step, 0)
  end

  test "a record in another state is refused, even with the same version", ctx do
    Repo.update_all(Step, set: [current_state: "skipped"])

    for name <- ["dispatch", "revise"],
        do: assert({:error, :state_changed} = Lifecycle.transition(ctx.step, :system, name))

    unchanged(%{ctx.step | current_state: "skipped"}, 0)
  end

  test "a transition with a trigger is refused, not run without it", ctx do
    assert {:error, :journal_unavailable} = Lifecycle.transition(ctx.step, :system, "skip")
    unchanged(ctx.step, 0)
  end

  test "a self-transition advances the version and refuses stale revisions", ctx do
    assert {:ok, revised} = Lifecycle.transition(ctx.step, :system, "revise")
    assert revised.lock_version == 2
    assert revised.current_state == ctx.step.current_state
    assert {:error, :state_changed} = Lifecycle.transition(ctx.step, :system, "revise")
    assert Repo.reload!(revised) == revised
    assert Journal.verify_chain() == {:ok, 1}
  end

  test "a stale version with the same state is refused", ctx do
    Repo.update_all(Step, inc: [lock_version: 1])
    assert {:error, :state_changed} = Lifecycle.transition(ctx.step, :system, "dispatch")
    unchanged(%{ctx.step | lock_version: 2}, 0)
  end

  test "competing system transitions commit exactly one entry", ctx do
    results =
      1..2
      |> Task.async_stream(fn _ -> Lifecycle.transition(ctx.step, :system, "dispatch") end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert {:error, :state_changed} in results
    assert Enum.count(results, &match?({:ok, %Step{}}, &1)) == 1
    assert Repo.one!(Entry).principal == "system:exos"
    assert Journal.verify_chain() == {:ok, 1}
  end

  describe "inside a larger write" do
    test "two records move with one entry that both share", ctx do
      other = Repo.insert!(%Step{})

      assert {:ok, {entry, entry}} =
               Writer.run(fn ->
                 {:ok, {_, first}} = Lifecycle.move(ctx.step, "dispatch", &append/1)
                 {:ok, {_, same}} = Lifecycle.move(other, "dispatch", fn _ -> {:ok, first} end)
                 {:ok, {first, same}}
               end)

      assert [%{current_state: "running"}, %{current_state: "running"}] = Repo.all(Step)
      assert Journal.verify_chain() == {:ok, 1}
    end

    test "a second move that fails takes the first one and its entry back", ctx do
      other = Repo.insert!(%Step{})

      failures = [
        # Another writer job moved it in between.
        {%{other | lock_version: 7}, &append/1, :state_changed},
        {%{other | current_state: "running"}, &append/1, :invalid_transition},
        {other, fn _ -> {:error, :reader_key_changed} end, :reader_key_changed}
      ]

      for {second, record_entry, reason} <- failures do
        assert {:error, reason} ==
                 Writer.run(fn ->
                   {:ok, _} = Lifecycle.move(ctx.step, "dispatch", &append/1)
                   Lifecycle.move(second, "dispatch", record_entry)
                 end)

        unchanged(ctx.step, 0)
        unchanged(other, 0)
      end
    end

    test "a failed move that the caller ignores still takes everything back", ctx do
      other = Repo.insert!(%Step{})

      failures = [
        {%{other | lock_version: 7}, "dispatch", &append/1, :state_changed},
        {%{other | current_state: "running"}, "dispatch", &append/1, :invalid_transition},
        {other, "unknown", &append/1, :invalid_transition},
        {other, "dispatch", fn _ -> {:error, :reader_key_changed} end, :reader_key_changed},
        {other, "dispatch", fn _ -> :ok end, :journal_unavailable}
      ]

      for {second, name, record_entry, reason} <- failures do
        test = self()

        assert {:error, :rollback} =
                 Writer.run(fn ->
                   {:ok, _} = Lifecycle.move(ctx.step, "dispatch", &append/1)
                   send(test, {:second, Lifecycle.move(second, name, record_entry)})
                   {:ok, :ignored}
                 end)

        assert_received {:second, {:error, ^reason}}
        unchanged(ctx.step, 0)
        unchanged(other, 0)
      end
    end

    test "an unknown caller that the write ignores takes everything back too", ctx do
      other = Repo.insert!(%Step{})
      test = self()

      assert {:error, :rollback} =
               Writer.run(fn ->
                 {:ok, _} = Lifecycle.move(ctx.step, "dispatch", &append/1)
                 refused = Lifecycle.transition_in_transaction(other, "agent:pi", "dispatch")
                 send(test, refused)
                 {:ok, :ignored}
               end)

      assert_received {:error, :invalid_actor}
      unchanged(ctx.step, 0)
      unchanged(other, 0)
    end

    test "only the journal writer can move a record", ctx do
      # Not even with an entry that is already there, which needs no append.
      reuse = fn -> Lifecycle.move(ctx.step, "dispatch", fn _ -> {:ok, %Entry{}} end) end
      assert reuse.() == {:error, :journal_unavailable}
      assert Repo.transaction(reuse) == {:ok, {:error, :journal_unavailable}}

      unchanged(ctx.step, 0)
    end
  end

  defp append(step),
    do: Journal.append_in_transaction(%{kind: "test", metadata: %{"id" => step.id}}, 1)

  defp counts do
    for [table] <- Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows,
        into: %{} do
      {table, Repo.query!("SELECT count(*) FROM \"#{table}\"").rows |> hd() |> hd()}
    end
  end

  defp unchanged(step, count) do
    assert Repo.reload!(step) == step
    assert Journal.verify_chain() == {:ok, count}
  end

  defp abort_append(kind) do
    Repo.query!("""
    CREATE TRIGGER offline BEFORE INSERT ON journal_entries
    WHEN NEW.kind = '#{kind}' BEGIN SELECT RAISE(ABORT, 'write failed'); END
    """)
  end
end
