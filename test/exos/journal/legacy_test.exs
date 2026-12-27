defmodule ExOS.Journal.LegacyTest do
  @moduledoc "An upgrade from before receipts named their dispatch and approvals their time."
  use ExOS.DataCase

  alias ExOS.{Journal, OldDatabase, UUIDv7}

  @moduletag :tmp_dir
  @before 20_261_213_082_858
  @digest String.duplicate("a", 64)

  # Two records without the fields that `extend_journal` binds, as that version wrote them.
  defp legacy do
    admission =
      OldDatabase.append("routed_request", %{
        "method" => "POST",
        "route" => "context:executions",
        "body" => %{"sha256" => @digest}
      })

    receipt = %{
      "admission_sequence" => admission,
      "execution_id" => UUIDv7.generate(),
      "step_id" => "step",
      "operation_id" => "read",
      "contract_version" => "1",
      "request_sha256" => @digest,
      "deadline" => 300
    }

    OldDatabase.insert("executions", %{
      id: receipt["execution_id"],
      gateway: "macus",
      principal: "owner",
      target: "host",
      dispatch_id: "original",
      request_sha256: @digest,
      step_id: "step",
      operation_id: "read",
      contract_version: "1",
      deadline: 300,
      journal_sequence: OldDatabase.append("execution_recorded", receipt)
    })

    plan = %{
      "approval_id" => UUIDv7.generate(),
      "plan_sha256" => @digest,
      "expires_at" => 200
    }

    request = OldDatabase.append("approval_requested", plan)

    decision =
      OldDatabase.append(
        "approval_decided",
        Map.merge(plan, %{"decision" => "approve", "request_sequence" => request}),
        %{principal: "reviewer"}
      )

    OldDatabase.insert("capability_approvals", %{
      id: plan["approval_id"],
      plan_sha256: @digest,
      issued_at: 98,
      expires_at: 200,
      approver_gateway: "macus",
      approver_principal: "reviewer",
      decision: "approve",
      request_sequence: request,
      decision_sequence: decision
    })
  end

  defp entries(limit),
    do: Repo.query!("SELECT * FROM journal_entries ORDER BY 1 LIMIT #{limit}").rows

  defp metadata(kind) do
    [[text]] = Repo.query!("SELECT metadata FROM journal_entries WHERE kind = '#{kind}'").rows
    Jason.decode!(text)
  end

  test "binds both missing values and changes no earlier entry", %{tmp_dir: dir} do
    OldDatabase.at(dir, @before, fn ->
      legacy()
      old = entries(4)
      OldDatabase.migrate()
      assert entries(4) == old
      assert Journal.verify_chain() == {:ok, 6}

      assert %{"source_sequence" => 2, "dispatch_id" => "original", "request_sha256" => @digest} =
               metadata("receipt_bound")

      assert %{"source_sequence" => 3, "issued_at" => 98} = metadata("approval_bound")

      assert %{rows: [["recorded", 1]]} =
               Repo.query!("SELECT current_state, lock_version FROM executions")

      assert %{rows: [["approved", 2]]} =
               Repo.query!("SELECT current_state, lock_version FROM capability_approvals")
    end)
  end

  test "keeps the bindings when it runs again after a rollback", %{tmp_dir: dir} do
    OldDatabase.at(dir, @before, fn ->
      legacy()
      OldDatabase.migrate()
      bound = entries(100)
      OldDatabase.rollback(20_261_214_193_810)
      OldDatabase.migrate()
      assert entries(100) == bound
    end)
  end

  for {table, column, value} <- [
        {"executions", "stage", "running"},
        {"executions", "outcome_code", "ok"},
        {"capability_approvals", "decision", "deny"},
        {"capability_approvals", "plan_sha256", "incorrect"}
      ] do
    test "a row with another #{column} in #{table} stops it and binds nothing", %{tmp_dir: dir} do
      OldDatabase.at(dir, @before, fn ->
        legacy()
        Repo.query!("UPDATE #{unquote(table)} SET #{unquote(column)} = '#{unquote(value)}'")
        old = entries(100)
        assert_raise RuntimeError, "journal projection mismatch", &OldDatabase.migrate/0
        assert entries(100) == old
      end)
    end
  end
end
