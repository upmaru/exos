defmodule ExOS.Lifecycle.EarlierJournalTest do
  @moduledoc """
  The fixture is what ExOS wrote just before executions, approvals and installations were
  governed: the journal, its rows, the activity feed and the snapshot, with a record in
  every state that ExOS could write.
  """
  use ExOS.DataCase

  alias ExOS.Capability.{Approval, Audit}
  alias ExOS.{Executions, Journal, OldDatabase}
  alias ExOS.Executions.{Events, Execution, Snapshot}
  alias ExOS.Journal.Replay

  @moduletag :tmp_dir
  @before 20_261_227_100_019
  @governed 20_261_227_101_044
  @fixture "test/fixtures/journal-before-governed-records.json" |> File.read!() |> Jason.decode!()
  @tables ~w(executions capability_approvals policy_installations)
  @host "exos-vz-1"

  defp rows(table) do
    %{columns: columns, rows: rows} = Repo.query!("SELECT * FROM #{table} ORDER BY id")
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  defp store(tables, source) do
    for table <- tables, row <- source[table], do: OldDatabase.insert(table, row)
  end

  # Runs in a database of the earlier version that holds these rows.
  defp earlier(dir, fun) do
    OldDatabase.at(dir, @before, fn ->
      store(["journal_entries" | @tables], @fixture["rows"])
      fun.()
    end)
  end

  defp migrated(dir) do
    earlier(dir, fn ->
      OldDatabase.migrate(to: @governed)
      assert {:ok, 57} = Journal.verify_chain()
      Map.new(@tables, &{&1, rows(&1)})
    end)
  end

  test "each row keeps its state and gets the version of its history", %{tmp_dir: dir} do
    after_it = migrated(dir)

    for row <- after_it["executions"] do
      old = Enum.find(@fixture["rows"]["executions"], &(&1["id"] == row["id"]))
      assert row["current_state"] == old["stage"]
      assert Map.drop(row, ["current_state", "lock_version"]) == Map.delete(old, "stage")
    end

    assert Enum.frequencies_by(after_it["executions"], &{&1["current_state"], &1["lock_version"]}) ==
             %{
               {"recorded", 1} => 1,
               {"running", 2} => 1,
               {"not_submitted", 2} => 1,
               {"denied", 2} => 1,
               {"denied", 3} => 1,
               {"succeeded", 3} => 2,
               {"failed", 3} => 1,
               {"indeterminate", 3} => 1
             }

    assert Enum.frequencies_by(
             after_it["capability_approvals"],
             &{&1["current_state"], &1["lock_version"]}
           ) == %{
             {"pending", 1} => 1,
             {"approved", 2} => 1,
             {"denied", 2} => 1,
             {"expired", 2} => 1,
             {"expired", 3} => 1,
             {"consumed", 3} => 2
           }

    assert [
             %{"current_state" => "ended", "lock_version" => 2, "ended_at" => ended},
             %{"current_state" => "active", "lock_version" => 1, "ended_at" => nil}
           ] = after_it["policy_installations"]

    assert ended
  end

  test "the migrated rows are what the journal gives, and a rebuild gives them again", %{
    tmp_dir: dir
  } do
    after_it = migrated(dir)
    store(["journal_entries"], @fixture["rows"])
    store(@tables, after_it)
    assert {:ok, 57} = Replay.verify()

    Repo.delete_all(Execution)
    Repo.delete_all(Approval)
    assert {:ok, 57} = Replay.rebuild()
    assert Map.new(@tables, &{&1, rows(&1)}) == after_it
  end

  test "the feed and the snapshot say the same as before", %{tmp_dir: dir} do
    after_it = migrated(dir)
    store(["journal_entries"], @fixture["rows"])
    store(@tables, after_it)
    previous = for key <- [Audit, Executions], do: {key, Application.fetch_env(:exos, key)}
    caller = {"macus", "owner", @host}
    Application.put_env(:exos, Audit, %{caller => ["journal.read"]})
    Application.put_env(:exos, Executions, %{caller => %{read_own: true}})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end
    end)

    a = %{
      gateway: "macus",
      principal: "owner",
      target: @host,
      api_version: "1",
      generation: nil,
      scopes: ["executions.read", "journal.read"]
    }

    feed =
      Stream.unfold(0, fn
        nil ->
          nil

        cursor ->
          {:ok, page} = Events.page(a, "activity:" <> @host, cursor)
          {page.events, if(page.more, do: page.after)}
      end)

    events = for page <- feed, {name, payload} <- page, do: [name, payload]
    assert length(events) == 36
    assert events |> Jason.encode!() |> Jason.decode!() == @fixture["feed"]

    # The pending approval in the recorded snapshot has expired by now.
    {:ok, snapshot} = Snapshot.page(a, nil)

    assert Enum.map(snapshot.executions, fn e ->
             %{
               "id" => e.id,
               "stage" => e.current_state,
               "outcome_code" => e.outcome_code,
               "journal_sequence" => e.journal_sequence
             }
           end) == @fixture["snapshot"]["executions"]
  end

  test "the previous version finds its rows again after a rollback", %{tmp_dir: dir} do
    earlier(dir, fn ->
      schema = fn ->
        Repo.query!("SELECT type, name FROM sqlite_master ORDER BY type, name").rows
      end

      read = fn ->
        tables = Map.new(["journal_entries" | @tables], &{&1, order(&1)})
        {tables, Repo.query!("SELECT * FROM execution_steps ORDER BY 1")}
      end

      original = {schema.(), read.()}
      OldDatabase.migrate(to: @governed)
      steps = Repo.query!("SELECT * FROM execution_steps ORDER BY 1")
      assert steps == original |> elem(1) |> elem(1)
      OldDatabase.rollback(@governed)
      assert {schema.(), read.()} == original
    end)
  end

  defp order(table) do
    %{columns: columns, rows: rows} = Repo.query!("SELECT * FROM #{table} ORDER BY 1")
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end
end
