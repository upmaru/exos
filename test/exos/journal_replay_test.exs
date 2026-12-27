defmodule ExOS.JournalReplayTest do
  use ExOS.DataCase

  alias ExOS.Capability.Approval
  alias ExOS.{Executions, Journal, UUIDv7}
  alias ExOS.Executions.{Events, Execution}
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

  @tag :tmp_dir
  test "a stream snapshot survives a committed transition between its receipt and history queries",
       %{tmp_dir: dir} do
    {receipt, _} = legacy()
    {:ok, :bound} = upgrade()
    records = Repo.all(from e in Entry, order_by: e.sequence)

    transition =
      append("execution_not_submitted", %{
        "execution_id" => receipt.id,
        "step_id" => "step",
        "deadline" => 300
      })

    tables =
      Repo.query!(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name IN ('executions','journal_cuts','journal_entries')"
      ).rows

    path = Path.join(dir, "snapshots.db")

    disk =
      start_supervised!(
        {Repo,
         name: __MODULE__.Disk,
         database: path,
         pool: DBConnection.ConnectionPool,
         pool_size: 2,
         journal_mode: :wal}
      )

    prior = Application.fetch_env(:exos, Executions)
    Application.put_env(:exos, Executions, %{{"gateway", "owner", "host"} => %{read_own: true}})

    on_exit(fn ->
      File.rm(path)

      case prior do
        {:ok, config} -> Application.put_env(:exos, Executions, config)
        :error -> Application.delete_env(:exos, Executions)
      end
    end)

    Repo.put_dynamic_repo(disk)
    for [ddl] <- tables, do: Repo.query!(ddl)
    Enum.each(records, &Repo.insert!/1)
    Repo.insert!(receipt)
    a = Map.merge(@actor, %{api_version: "1", generation: nil, scopes: ["executions.read"]})
    topic = "executions:" <> receipt.id
    parent = self()

    reader =
      Task.async(fn ->
        Repo.put_dynamic_repo(disk)

        :ok =
          :telemetry.attach(
            __MODULE__,
            Repo.config()[:telemetry_prefix] ++ [:query],
            &__MODULE__.pause_read/4,
            {self(), parent}
          )

        Events.page(a, topic, 0)
      end)

    on_exit(fn -> :telemetry.detach(__MODULE__) end)
    assert_receive :read_receipt, 2_000

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.insert!(transition)

        Repo.update_all(Execution,
          set: [stage: "not_submitted", journal_sequence: transition.sequence]
        )
      end)

    send(reader.pid, :resume)

    assert {:ok, %{events: [{"execution", %{stage: "recorded"}}], after: 5, more: false}} =
             Task.await(reader)

    assert {:ok, %{events: [{"execution", %{stage: "not_submitted"}}], after: 6, more: false}} =
             Events.page(a, topic, 5)
  end

  def pause_read(_, _, %{source: "executions"}, {pid, parent}) when pid == self() do
    :telemetry.detach(__MODULE__)
    send(parent, :read_receipt)

    receive do
      :resume -> :ok
    after
      4000 -> :timeout
    end
  end

  def pause_read(_, _, _, _), do: :ok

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
