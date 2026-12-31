defmodule ExOS.Normals.ReservationsTest do
  use ExOS.DataCase

  import ExOS.JournalFixtures

  alias ExOS.Capability.{Approval, Approvals, Audit}
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Projection, Replay, Writer}
  alias ExOS.Normals.Reservations

  @limits %{"cpu" => 2, "memory_bytes" => 100, "disk_bytes" => 200}
  @one Map.put(@limits, "instances", 1)
  @zero %{"cpu" => 0, "memory_bytes" => 0, "disk_bytes" => 0, "instances" => 0}

  setup do
    {public, gateway} = keypair()
    :ok = Keys.put(seed(public))
    on_exit(fn -> Keys.put({:error, :no_seed}) end)
    :ok = ExOS.Journal.sync_reader_key()
    {:ok, gateway: gateway}
  end

  defp mark do
    {:ok, sequence} = Reservations.watermark()
    sequence
  end

  defp totals(sequence, names \\ ["web"], operations \\ ["thing"]) do
    Writer.run(fn -> Reservations.totals(sequence, host_id(), names, operations) end)
  end

  # The fixture's governed operation is "thing". Append its approval and make
  # one intent move both records, as the writer does at admission.
  defp admit(id, extra) do
    execution = Projection.checked(Execution, id)
    approver = %{principal: "owner", gateway: "macus", target: execution.target}
    now = System.os_time(:millisecond)
    request = Projection.checked(Approval, id)
    step = %{operation_id: "thing", contract_version: "1"}
    {:ok, :approve} = Approvals.record(approver, request, step, {:approve, %{}, nil}, now)
    approval = Projection.checked(Approval, id)

    metadata =
      Map.merge(extra, %{
        "operation_id" => "thing",
        "contract_version" => "1",
        "execution_id" => id,
        "approval_id" => id,
        "decision_sequence" => approval.decision_sequence,
        "plan_sha256" => approval.plan_sha256
      })

    attrs = Map.take(execution, [:principal, :gateway, :target])
    attrs = Map.merge(attrs, %{kind: "capability_intent", metadata: metadata})
    append = fn -> Audit.append_and_project(attrs, now) end
    {:ok, {_, intent}} = Projection.move(approval, attrs.kind, metadata, append)
    {:ok, intent}
  end

  defp create(who, name, extra \\ %{"reservation" => @limits}) do
    id = execution_in(who, name, :waits)
    {:ok, _} = Replay.rebuild()
    {:ok, intent} = Writer.run(fn -> admit(id, extra) end)
    intent
  end

  defp progress(intent, kind, fields) do
    {:ok, entry} = Writer.run(fn -> Audit.progress(intent, kind, fields, nil) end)
    entry
  end

  test "each admission counts once across principals, projects and repeated grants" do
    create("a", "web")
    create("b", "web")
    create("c", "api", %{"reservation" => %{@limits | "cpu" => 3}})
    create("d", "elsewhere", %{})
    execution_in("a", "web", :waits)
    other = execution_in("a", "web", :waits, "other-target")
    {:ok, _} = Replay.rebuild()
    {:ok, _} = Writer.run(fn -> admit(other, %{}) end)
    before = mark()
    assert {:ok, %{"web" => @zero}} = totals(before, ["web"], ["different"])

    assert {:ok,
            %{
              "web" => %{"instances" => 2, "cpu" => 4, "memory_bytes" => 200, "disk_bytes" => 400},
              "api" => %{@one | "cpu" => 3}
            }} == totals(before, ["web", "web", "api"], ["thing", "thing"])
  end

  test "twenty writers with the same sample see the preceding reservations across projects" do
    ids = for name <- ["web", "api"], n <- 1..10, do: execution_in("agent-#{n}", name, :waits)
    {:ok, _} = Replay.rebuild()
    before = mark()

    tasks = for id <- ids, do: Task.async(fn -> Writer.run(fn -> take_last(id, before) end) end)
    results = Task.await_many(tasks)
    assert Enum.count(results, &(&1 == {:ok, :taken})) == 1
    assert Enum.count(results, &(&1 == {:ok, :full})) == 19
    assert {:ok, _} = Replay.verify()
  end

  # A synthetic one-place limit. The accounting and the intent share the writer transaction.
  defp take_last(id, before) do
    {:ok, held} = Reservations.totals(before, host_id(), ["web", "api"], ["thing"])

    if held["web"]["memory_bytes"] + held["api"]["memory_bytes"] == 0 do
      {:ok, _} = admit(id, %{"reservation" => @limits})
      {:ok, :taken}
    else
      {:ok, :full}
    end
  end

  test "the read includes writes that ended while it ran, even ones that began then" do
    old = create("a", "web")
    progress(old, "capability_outcome", %{"code" => "ok"})
    open = create("a", "web")
    before = mark()
    progress(open, "capability_outcome", %{"code" => "failed"})
    new = create("a", "web")
    progress(new, "capability_outcome", %{"code" => "ok"})
    assert {:ok, %{"web" => %{"instances" => 2}}} = totals(before)
    assert {:ok, %{"web" => @zero}} = totals(mark())
  end

  test "acceptance, loss and replay keep the reservation until a definite correction" do
    intent = create("a", "web")
    native = %{"native_operation_id" => "operation"}
    progress(intent, "capability_accepted", native)
    assert {:ok, %{"web" => @one}} = totals(mark())
    lost = progress(intent, "capability_outcome", Map.put(native, "code", "indeterminate"))
    {:ok, _} = Replay.rebuild()
    before = mark()
    assert {:ok, %{"web" => @one}} = totals(before)

    progress(
      intent,
      "capability_reconciled",
      Map.merge(native, %{"outcome_sequence" => lost.sequence, "code" => "ok"})
    )

    assert {:ok, %{"web" => @one}} = totals(before)
    assert {:ok, %{"web" => @zero}} = totals(mark())
    assert {:ok, _} = Replay.verify()
  end

  test "a cut past the read invalidates it and retains the open reservation", %{gateway: gateway} do
    before = mark()
    append_in("a", nil, "policy", %{})
    boundary = mark()
    create("a", "web")
    cut!(host_id(), keypair(), gateway, boundary)
    assert {:error, :stale_usage} = totals(before)
    assert {:ok, %{"web" => @one}} = totals(boundary)
    assert {:ok, _} = Replay.rebuild()
    assert {:ok, %{"web" => @one}} = totals(mark())
  end

  test "only the writer with an explicit scope and a possible watermark can count" do
    before = mark()

    assert {:error, :journal_unavailable} =
             Reservations.totals(before, host_id(), ["web"], ["thing"])

    assert {:error, :stale_usage} = totals(before + 1)
    assert {:error, :stale_usage} = totals(-1)
    assert {:error, :journal_unavailable} = totals(before, [])
    assert {:error, :journal_unavailable} = totals(before, ["web"], [])
    assert {:error, :journal_unavailable} = totals(before, ["*"])
  end

  test "a row that no longer agrees with its journal cannot supply a count" do
    intent = create("a", "web")
    row = from x in Execution, where: x.intent_sequence == ^intent.sequence
    {1, nil} = Repo.update_all(row, inc: [lock_version: 1])
    assert {:error, :journal_unavailable} = totals(mark())
  end

  test "a missing provider marker or a lost intent is not proof of an unrelated operation" do
    intent = create("a", "web")
    assert {:error, :journal_unavailable} = totals(mark(), ["web"], :providers)
    row = from x in Execution, where: x.intent_sequence == ^intent.sequence
    {1, nil} = Repo.update_all(row, set: [intent_sequence: nil])
    assert {:error, :journal_unavailable} = totals(mark(), ["web"], :providers)
  end

  test "one bad reservation invalidates the whole count" do
    create("a", "web")

    for extra <- [
          %{},
          %{"reservation" => nil},
          %{"reservation" => Map.delete(@limits, "disk_bytes")},
          %{"reservation" => Map.put(@limits, "unexpected", 2)},
          %{"reservation" => %{@limits | "cpu" => 0}},
          %{"reservation" => %{@limits | "memory_bytes" => -1}},
          %{"reservation" => %{@limits | "disk_bytes" => "1"}}
        ] do
      intent = create("b", "api", extra)
      assert {:error, :journal_unavailable} = totals(mark(), ["web", "api"])
      progress(intent, "capability_outcome", %{"code" => "failed"})
      assert {:ok, %{"web" => @one, "api" => @zero}} = totals(mark(), ["web", "api"])
    end
  end
end
