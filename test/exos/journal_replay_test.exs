defmodule ExOS.JournalReplayTest do
  use ExOS.DataCase

  alias ExOS.Capability.Approval
  alias ExOS.{Executions, Journal, UUIDv7}
  alias ExOS.Executions.{Events, Execution}
  alias ExOS.Journal.{Entry, Replay}

  @actor %{target: "host", principal: "owner", gateway: "gateway"}
  @digest String.duplicate("a", 64)

  defp append(kind, metadata) do
    {:ok, entry} = Journal.append(Map.merge(@actor, %{kind: kind, metadata: metadata}), now: 100)
    entry
  end

  defp records do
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
        "dispatch_id" => "original",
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
        "issued_at" => 98,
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

  @tag :tmp_dir
  test "a stream snapshot survives a committed transition between its receipt and history queries",
       %{tmp_dir: dir} do
    {receipt, _} = records()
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
          set: [
            current_state: "not_submitted",
            reason: "expired",
            lock_version: 2,
            journal_sequence: transition.sequence
          ]
        )
      end)

    send(reader.pid, :resume)

    assert {:ok, %{events: [{"execution", %{stage: "recorded"}}], after: 3, more: false}} =
             Task.await(reader)

    assert {:ok, %{events: [{"execution", %{stage: "not_submitted"}}], after: 4, more: false}} =
             Events.page(a, topic, 3)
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

  test "records are rebuilt as they were" do
    {execution, approval} = records()
    Repo.delete_all(Execution)
    Repo.delete_all(Approval)
    assert {:ok, 3} = Replay.rebuild()
    assert Repo.one!(Execution) == execution
    assert Repo.one!(Approval) == approval
    assert {:ok, 3} = Replay.verify()
  end

  test "a row that differs from the journal, or is missing, is noticed" do
    records()

    for schema <- [Execution, Approval] do
      row = Repo.one!(schema)
      changed = [deadline: 301, expires_at: 201, current_state: "denied", lock_version: 2]

      for {field, value} <- changed, field in schema.__schema__(:fields) do
        Repo.update_all(schema, set: [{field, value}])
        assert {:error, :journal_unavailable} = Replay.verify()
        Repo.update_all(schema, set: [{field, Map.fetch!(row, field)}])
        assert {:ok, 3} = Replay.verify()
      end

      Repo.delete_all(schema)
      assert {:error, :journal_unavailable} = Replay.verify()
      Repo.insert!(row)
    end

    assert {:ok, 3} = Replay.verify()
  end

  for {kind, id, field} <- [
        {"execution_recorded", "execution_id", "dispatch_id"},
        {"approval_requested", "approval_id", "issued_at"}
      ] do
    test "an #{kind} entry without #{field} is not rebuilt" do
      records = records()
      m = Journal.metadata(Repo.get_by!(Entry, kind: unquote(kind)))
      append(unquote(kind), %{Map.delete(m, unquote(field)) | unquote(id) => UUIDv7.generate()})
      assert {:error, :journal_unavailable} = Replay.rebuild()
      assert {Repo.one!(Execution), Repo.one!(Approval)} == records
    end
  end

  test "a transition of a record that never existed cannot be skipped during recovery" do
    append("execution_not_submitted", %{"execution_id" => UUIDv7.generate(), "deadline" => 300})
    assert {:error, :journal_unavailable} = Replay.rebuild()
  end

  test "a damaged hash or invalid metadata prevents rebuild without deleting records" do
    {record, _} = records()
    Repo.query!("DROP TRIGGER journal_entries_no_update")
    Repo.query!("UPDATE journal_entries SET principal = 'someone' WHERE sequence = 1")
    assert {:error, {:broken_at, 1}} = Replay.rebuild()
    assert Repo.one!(Execution) == record
  end
end
