defmodule ExOS.JournalReplayTest do
  use ExOS.DataCase

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.{Journal, UUIDv7}
  alias ExOS.Journal.{Entry, Replay, Writer}

  @actor %{target: "host", principal: "owner", gateway: "gateway"}
  @digest String.duplicate("a", 64)

  defp append(kind, metadata) do
    {:ok, entry} = Journal.append(Map.merge(@actor, %{kind: kind, metadata: metadata}), now: 100)
    entry
  end

  defp legacy do
    admission =
      append("routed_request", %{
        "method" => "POST",
        "route" => "context:executions",
        "body" => %{"sha256" => @digest}
      })

    id = UUIDv7.generate()

    source =
      append("execution_recorded", %{
        "admission_sequence" => admission.sequence,
        "execution_id" => id,
        "step_id" => "step",
        "operation_id" => "read",
        "contract_version" => "1",
        "request_sha256" => @digest,
        "deadline" => 300
      })

    record =
      Repo.insert!(
        struct!(
          Execution,
          Map.merge(@actor, %{
            id: id,
            dispatch_id: "original",
            step_id: "step",
            operation_id: "read",
            contract_version: "1",
            request_sha256: @digest,
            deadline: 300,
            journal_sequence: source.sequence
          })
        )
      )

    aid = UUIDv7.generate()

    request =
      append("approval_requested", %{
        "approval_id" => aid,
        "plan_sha256" => @digest,
        "expires_at" => 200
      })

    approval =
      Repo.insert!(%Approval{
        id: aid,
        plan_sha256: @digest,
        issued_at: 98,
        expires_at: 200,
        request_sequence: request.sequence
      })

    {record, approval}
  end

  defp upgrade do
    Writer.run(fn ->
      :ok = Replay.upgrade!(&Journal.append_in_transaction(&1, 110))
      {:ok, :bound}
    end)
  end

  test "one upgrade binds both missing values without changing any prior bytes" do
    {execution, approval} = legacy()
    old = Repo.all(from e in Entry, order_by: e.sequence)
    assert {:error, :journal_unavailable} = Replay.rebuild()
    assert {:ok, :bound} = upgrade()
    assert {:ok, :bound} = upgrade()
    assert Repo.all(from e in Entry, where: e.sequence <= 3, order_by: e.sequence) == old

    assert %{"source_sequence" => 2, "dispatch_id" => "original", "request_sha256" => @digest} =
             Journal.metadata(Repo.get_by!(Entry, kind: "receipt_bound"))

    assert %{"source_sequence" => 3, "issued_at" => 98} =
             Journal.metadata(Repo.get_by!(Entry, kind: "approval_bound"))

    Repo.delete_all(Execution)
    Repo.delete_all(Approval)
    assert {:ok, 5} = Replay.rebuild()
    assert Repo.one!(Execution) == execution
    assert Repo.one!(Approval) == approval
    assert {:ok, 5} = Replay.verify()
  end

  test "a mismatched legacy record rolls back even an earlier valid binding" do
    {record, _} = legacy()
    Repo.update_all(Approval, set: [plan_sha256: "incorrect"])
    assert {:error, :journal_unavailable} = upgrade()
    assert {:ok, 3} = Journal.verify_chain()
    assert Repo.one!(Execution) == record
  end

  test "a second binding or an unrelated binding cannot redirect a dispatch" do
    {record, _} = legacy()
    assert {:ok, :bound} = upgrade()
    original = Journal.metadata(Repo.get_by!(Entry, kind: "receipt_bound"))
    append("receipt_bound", %{original | "dispatch_id" => "second"})
    assert {:error, :journal_unavailable} = Replay.rebuild()
    assert Repo.one!(Execution) == record
  end

  test "an orphan binding cannot be skipped during recovery" do
    append("receipt_bound", %{"execution_id" => UUIDv7.generate(), "dispatch_id" => "missing"})
    assert {:error, :journal_unavailable} = Replay.rebuild()
  end

  test "a damaged hash or invalid metadata prevents rebuild without deleting records" do
    {record, _} = legacy()
    assert {:ok, :bound} = upgrade()
    Repo.query!("DROP TRIGGER journal_entries_no_update")
    Repo.query!("UPDATE journal_entries SET principal = 'someone' WHERE sequence = 1")
    assert {:error, {:broken_at, 1}} = Replay.rebuild()
    assert Repo.one!(Execution) == record
  end
end
