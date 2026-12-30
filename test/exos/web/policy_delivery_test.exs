defmodule ExOS.Web.PolicyDeliveryTest do
  @moduledoc """
  Writes that wait for an approval while the host delivers another baseline.
  """
  use ExOS.GovernedWriteCase

  import Ecto.Query, only: [from: 2]

  alias ExOS.Executions.{Execution, Pending}
  alias ExOS.{GovernedFixture, Journal, Repo}
  alias ExOS.Journal.{Entry, Replay}
  alias ExOS.Policy.Store

  @moduletag :tmp_dir
  @projects ["agents", "api"]
  @agents %{"project" => "agents", "name" => "web"}
  @api %{"project" => "api", "name" => "web"}

  setup %{tmp_dir: dir} do
    # The entry of the host is no limit here.
    GovernedFixture.allow_writes(@projects)
    # Not `:file`: ExUnit has the path of this test there.
    document = Path.join(dir, "baseline.json")
    baseline(document, ["agents"])
    stop_supervised!(Store)
    owner = File.stat!(dir).uid
    options = [mode: :baseline, issuer: "macus", target: host_id(), file: document, owner: owner]
    start_supervised!({Store, options})
    {:ok, document: document}
  end

  # Agents may write in `projects`, and `owner` approves in `approved`.
  defp documents(projects, approved) do
    approver = %{
      "principals" => ["owner"],
      "targets" => [host_id()],
      "operations" => GovernedFixture.operations(),
      "namespaces" => approved
    }

    %{
      "grants" => [GovernedFixture.grant(%{"namespaces" => projects})],
      "approvers" => [approver]
    }
  end

  defp baseline(document, projects, approved \\ @projects) do
    revision = System.unique_integer([:positive, :monotonic]) + 10
    fields = Map.put(documents(projects, approved), "revision", revision)
    File.write!(document <> ".new", GovernedFixture.document("baseline", fields))
    File.chmod!(document <> ".new", 0o640)
    File.rename!(document <> ".new", document)
  end

  # What the timer of the store does every five seconds.
  defp look do
    send(Store, :look)
    :sys.get_state(Store)
  end

  defp calls do
    receive do
      {:called, _, _} -> 1 + calls()
    after
      0 -> 0
    end
  end

  test "a wider baseline keeps a waiting create and opens the new project", ctx do
    %{key: key, document: document} = ctx
    store = Process.whereis(Store)
    id = submitted(key, @agents)
    refused(submit(key, body(@api)), 403, "execution_forbidden")

    baseline(document, @projects)
    look()
    # The owner still has to name the agent there.
    refused(submit(key, body(@api)), 403, "execution_forbidden")
    grants(documents(@projects, @projects))
    new = submitted(key, @api)

    for waiting <- [id, new] do
      approve(key, waiting)
      assert ended(waiting) == "succeeded"
    end

    assert calls() == 2
    assert Process.whereis(Store) == store
  end

  test "a narrower baseline ends what waits in the project that went away", ctx do
    %{key: key, document: document} = ctx
    baseline(document, @projects)
    look()
    grants(documents(@projects, @projects))
    [kept, decided] = for input <- [@agents, @api], do: submitted(key, input)

    baseline(document, ["agents"])
    look()
    # It waits until somebody decides, who may still do so in that project.
    assert Repo.get!(Execution, decided).current_state == "awaiting_approval"
    assert {409, "plan_not_allowed"} = decide(key, decided, decision(decided, "approve"))
    assert ended(decided) == "not_submitted"
    assert Repo.get!(Execution, decided).reason == "not_permitted"

    # The other one comes to the admission with an approval.
    baseline(document, @projects)
    look()
    admitted = submitted(key, @api)

    GovernedFixture.resolve_with(fn plan ->
      baseline(document, ["agents"])
      look()
      {:ok, plan}
    end)

    approve(key, admitted)
    assert ended(admitted) == "not_submitted"
    assert Repo.get!(Execution, admitted).reason == "not_permitted"
    assert calls() == 0

    GovernedFixture.resolve_with(&{:ok, &1})

    # Nobody may decide there any more. So it waits until the approval has expired.
    baseline(document, @projects)
    look()
    orphan = submitted(key, @api)
    baseline(document, ["agents"], ["agents"])
    look()
    assert {403, "approval_refused"} = decide(key, orphan, decision(orphan, "approve"))
    assert Repo.get!(Execution, orphan).current_state == "awaiting_approval"
    [{pid, _}] = Elixir.Registry.lookup(Pending.Names, orphan)
    send(pid, :expired)
    assert ended(orphan) == "not_submitted"
    assert calls() == 0

    approve(key, kept)
    assert ended(kept) == "succeeded"
    assert calls() == 1
    assert {:ok, _} = Replay.verify()
  end

  test "a decision and a narrower baseline at once have one order in the journal", ctx do
    %{key: key, document: document} = ctx

    ends =
      for query <- Enum.concat(0..40, [:never]) do
        baseline(document, @projects)
        look()
        grants(documents(@projects, @projects))
        id = submitted(key, @api)
        body = decision(id, "approve")
        baseline(document, ["agents"])

        # The store looks while the decision or the admission is at this query.
        if query == 0, do: look(), else: look_at(query)
        decided = decide(key, id, body)
        state = ended(id)
        :telemetry.detach("look")
        look()

        activated = last("policy", &(&1["event"] == "baseline"))
        approved = last("approval_decided", &(&1["approval_id"] == id))
        intent = last("capability_intent", &(&1["execution_id"] == id))

        # Each step that the old baseline allowed stands before the entry of the new one.
        assert decided == if(approved, do: {:ok, "approve"}, else: {409, "plan_not_allowed"})
        if approved, do: assert(approved < activated)
        if intent, do: assert(intent < activated)
        assert state == if(intent, do: "succeeded", else: "not_submitted")
        assert calls() == if(intent, do: 1, else: 0)
        state
      end

    assert hd(ends) == "not_submitted"
    assert List.last(ends) == "succeeded"
    assert {:ok, _} = Replay.verify()
  end

  # Whichever process asks the database for the n-th time from here on tells the store.
  defp look_at(query) do
    seen = :counters.new(1, [])
    store = Process.whereis(Store)

    :telemetry.attach(
      "look",
      [:ex_os, :repo, :query],
      fn _, _, _, _ ->
        :counters.add(seen, 1, 1)
        if :counters.get(seen, 1) == query, do: send(store, :look)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("look") end)
  end

  # The sequence of the newest entry of this kind that fits.
  defp last(kind, fits?) do
    from(e in Entry, where: e.kind == ^kind, order_by: [desc: e.sequence])
    |> Repo.all()
    |> Enum.find_value(&(fits?.(Journal.metadata(&1)) && &1.sequence))
  end
end
