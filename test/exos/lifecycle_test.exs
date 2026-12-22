defmodule ExOS.LifecycleTest do
  use ExOS.DataCase
  alias ExOS.{Admission, Journal, Lifecycle, Principal, UUIDv7}
  alias ExOS.Journal.{AssertionUse, Entry}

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
        actor: {:actor, Principal},
        table_name: "lifecycle_events",
        binary_id: ExOS.UUIDv7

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

  test "only successful admissions materialize principals and core owns the system identity",
       ctx do
    assert [%Principal{kind: "system", key: "system:exos"} = system] = Repo.all(Principal)
    assert {:ok, _} = UUIDv7.timestamp(system.id)
    {_, other} = keypair()
    assert {:error, %{code: :signature_invalid}} = admit(%{ctx | signing: other}, "agent:fake")
    assert {:error, %{code: :request_mismatch}} = admit(ctx, "system:exos")
    wrong = claims(%{"principal" => "agent:wrong", "audience" => "elsewhere"})
    assert {:error, _} = Admission.admit(signed_request(wrong, ctx.signing), seed: ctx.seed)
    assert [^system] = Repo.all(Principal)

    for key <- ["agent:pi", "agent:pi", "macus-owner:501", "gateway:local"] do
      assert {:ok, _} = admit(ctx, key)
    end

    assert Repo.aggregate(Principal, :count) == 4
    assert Repo.get_by!(Principal, key: "macus-owner:501").kind == "owner"
    assert Repo.get_by!(Principal, key: "gateway:local").kind == "gateway"
  end

  test "a failed admission append leaves no principal or claim", ctx do
    abort_append("routed_request")
    assert {:error, %{code: :journal_unavailable}} = admit(ctx, "agent:pi")
    refute Repo.get_by(Principal, key: "agent:pi")
    assert Repo.aggregate(AssertionUse, :count) == 0
    assert Journal.verify_chain() == {:ok, 0}
  end

  test "signed attribution, UUIDv7, immutable events and a minimal chained entry", ctx do
    assert {:ok, caller} = admit(ctx, "agent:pi")
    actor = Repo.get_by!(Principal, key: "agent:pi")
    assert actor.kind == "agent"
    assert {:ok, step} = Lifecycle.transition(ctx.step, caller, "dispatch")
    assert step.current_state == "running"
    assert step.lock_version == 2
    event = Repo.one!(Step.Event)
    assert {:ok, _} = UUIDv7.timestamp(event.id)
    assert event.resource_id == step.id
    assert event.actor_id == actor.id
    refute inspect(event.metadata) =~ ctx.step.input
    entry = Repo.get_by!(Entry, kind: "transition")
    assert entry.principal == actor.key
    assert entry.gateway == caller.assertion.gateway
    assert entry.target == caller.assertion.target

    assert Journal.metadata(entry) == %{
             "record_type" => "steps",
             "record_id" => step.id,
             "event_id" => event.id,
             "name" => "dispatch",
             "from" => "pending",
             "to" => "running"
           }

    assert Journal.verify_chain() == {:ok, 2}

    for sql <- [
          "UPDATE lifecycle_events SET name = 'tampered'",
          "DELETE FROM lifecycle_events",
          "INSERT OR REPLACE INTO lifecycle_events SELECT * FROM lifecycle_events"
        ] do
      assert_raise Exqlite.Error, ~r/append-only/, fn -> Repo.query!(sql) end
    end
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

  for table <- ~w(journal_entries lifecycle_events) do
    @table table
    test "an ignored insert into #{table} rolls back the transition", ctx do
      Repo.query!(
        "CREATE TRIGGER skip BEFORE INSERT ON #{@table} BEGIN SELECT RAISE(IGNORE); END"
      )

      assert {:error, :journal_unavailable} = Lifecycle.transition(ctx.step, :system, "dispatch")
      unchanged(ctx.step, 0)
    end
  end

  test "a change after Multi construction rolls the event back", ctx do
    # Move the row between Eventful's insert and its conditional update.
    Repo.query!("""
    CREATE TRIGGER race AFTER INSERT ON lifecycle_events
    BEGIN UPDATE steps SET current_state = 'skipped' WHERE id = NEW.resource_id; END
    """)

    assert {:error, :state_changed} = Lifecycle.transition(ctx.step, :system, "dispatch")
    unchanged(ctx.step, 0)
  end

  test "a self-transition advances the version and refuses stale revisions", ctx do
    assert {:ok, revised} = Lifecycle.transition(ctx.step, :system, "revise")
    assert revised.lock_version == 2
    assert revised.current_state == ctx.step.current_state
    assert {:error, :state_changed} = Lifecycle.transition(ctx.step, :system, "revise")
    assert Repo.aggregate(Step.Event, :count) == 1
    assert Journal.verify_chain() == {:ok, 1}
  end

  test "a stale version with the same state is refused", ctx do
    Repo.update_all(Step, inc: [lock_version: 1])
    assert {:error, :state_changed} = Lifecycle.transition(ctx.step, :system, "dispatch")
    unchanged(%{ctx.step | lock_version: 2}, 0)
  end

  test "competing system transitions commit exactly one event and one entry", ctx do
    results =
      1..2
      |> Task.async_stream(fn _ -> Lifecycle.transition(ctx.step, :system, "dispatch") end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert {:error, :state_changed} in results
    assert Enum.count(results, &match?({:ok, %Step{}}, &1)) == 1
    assert Repo.one!(Step.Event).actor_id == Repo.get_by!(Principal, key: "system:exos").id
    assert Repo.one!(Entry).principal == "system:exos"
    assert Journal.verify_chain() == {:ok, 1}
  end

  defp unchanged(step, count) do
    assert Repo.reload!(step) == step
    assert Repo.aggregate(Step.Event, :count) == 0
    assert Journal.verify_chain() == {:ok, count}
  end

  defp abort_append(kind) do
    Repo.query!("""
    CREATE TRIGGER offline BEFORE INSERT ON journal_entries
    WHEN NEW.kind = '#{kind}' BEGIN SELECT RAISE(ABORT, 'write failed'); END
    """)
  end
end
