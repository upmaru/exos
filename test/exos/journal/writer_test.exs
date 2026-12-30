defmodule ExOS.Journal.WriterTest do
  use ExOS.DataCase

  import ExUnit.CaptureLog

  alias ExOS.Journal
  alias ExOS.Journal.{AssertionUse, Entry, Writer}
  alias Exqlite.Sqlite3

  @writer __MODULE__.Writer

  setup do
    start_supervised!({Writer, name: @writer})
    :ok
  end

  # Occupies the writer for `ms` milliseconds and returns once the job has started.
  defp occupy(ms) do
    test = self()

    task =
      Task.async(fn ->
        Writer.run(
          fn ->
            send(test, :occupied)
            Process.sleep(ms)
            {:ok, :slow}
          end,
          server: @writer
        )
      end)

    assert_receive :occupied
    task
  end

  defp admit(id, opts) do
    Journal.admit(
      %ExOS.Assertion{gateway: "macus", id: id, deadline: now() + 60_000, principal: "owner"},
      %{},
      Keyword.put(opts, :writer, @writer)
    )
  end

  defp nothing_written do
    assert Repo.aggregate(Entry, :count) == 0
    assert Repo.aggregate(AssertionUse, :count) == 0
  end

  test "a job queued past its start deadline is skipped and leaves nothing behind" do
    slow = occupy(400)

    assert admit(assertion_id(), start_within: 100, timeout: 1_000) ==
             {:error, :journal_unavailable}

    assert Task.await(slow) == {:ok, :slow}
    nothing_written()
  end

  test "a job its caller abandoned never commits later" do
    slow = occupy(400)

    # The caller stops waiting at 200 ms; the writer reaches the job at about 400 ms.
    assert admit(assertion_id(), start_within: 100, timeout: 200) ==
             {:error, :journal_unavailable}

    assert Task.await(slow) == {:ok, :slow}
    _ = :sys.get_state(@writer)
    nothing_written()
  end

  test "a job that starts in time but overruns its commit deadline is rolled back" do
    id = assertion_id()

    # Commit deadline 250 ms, call timeout 400 ms: the caller still observes the rollback.
    result =
      Writer.run(
        fn ->
          Repo.insert!(%AssertionUse{
            gateway: "macus",
            assertion_id: id,
            expires_at: now() + 60_000,
            journal_sequence: 1
          })

          Process.sleep(300)
          {:ok, :late}
        end,
        server: @writer,
        start_within: 100,
        timeout: 400
      )

    assert result == {:error, :journal_unavailable}
    nothing_written()
  end

  @tag :tmp_dir
  test "a caller waits for SQLite if COMMIT outlasts the timeout", %{tmp_dir: dir} do
    # A reader in rollback journal mode permits INSERT but blocks COMMIT.
    # Use a separate database so the sandbox cannot turn COMMIT into a savepoint.
    path = Path.join(dir, "commit.db")

    repo =
      start_supervised!(
        {Repo,
         name: __MODULE__.DiskRepo,
         database: path,
         pool: DBConnection.ConnectionPool,
         pool_size: 1,
         journal_mode: :delete}
      )

    :sys.replace_state(@writer, fn state ->
      Repo.put_dynamic_repo(repo)
      state
    end)

    {:ok, reader} = Sqlite3.open(path)

    on_exit(fn ->
      Sqlite3.close(reader)
      File.rm(path)
    end)

    :ok =
      Sqlite3.execute(
        reader,
        "CREATE TABLE probe (id INTEGER PRIMARY KEY); BEGIN; SELECT * FROM probe"
      )

    test = self()

    task =
      Task.async(fn ->
        Writer.run(
          fn ->
            Repo.query!("INSERT INTO probe VALUES (1)")
            send(test, :inserted)
            {:ok, :written}
          end,
          server: @writer,
          start_within: 200,
          timeout: 500
        )
      end)

    assert_receive :inserted, 1_000
    result = Task.yield(task, 600)
    :ok = Sqlite3.execute(reader, "COMMIT")
    assert result == nil
    assert Task.await(task) == {:ok, :written}
    {:ok, statement} = Sqlite3.prepare(reader, "SELECT id FROM probe")
    assert {:ok, [[1]]} = Sqlite3.fetch_all(reader, statement)
    :ok = Sqlite3.release(reader, statement)
  end

  test "a caller exiting during a transaction rolls back its writes" do
    test = self()
    writer = Process.whereis(@writer)

    {caller, monitor} =
      spawn_monitor(fn ->
        Writer.run(
          fn ->
            Repo.insert!(%AssertionUse{
              gateway: "macus",
              assertion_id: assertion_id(),
              expires_at: now() + 60_000,
              journal_sequence: 1
            })

            send(test, :inserted)

            receive do
              :finish -> {:ok, :done}
            after
              1_000 -> {:error, :test_timeout}
            end
          end,
          server: @writer
        )
      end)

    assert_receive :inserted, 500
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    send(writer, :finish)
    _ = :sys.get_state(writer)
    nothing_written()
  end

  test "a job that starts and finishes in time commits" do
    slow = occupy(50)
    id = assertion_id()

    assert {:ok, %Entry{sequence: 1}} = admit(id, start_within: 1_000, timeout: 2_000)
    assert Task.await(slow) == {:ok, :slow}
    assert Repo.get_by!(AssertionUse, assertion_id: id).journal_sequence == 1
  end

  # A pool exits the process that asks it for a connection if it ends meanwhile.
  test "a job that exits is refused and the jobs behind it are still done" do
    writer = Process.whereis(@writer)
    :ok = :sys.suspend(writer)
    exits = fn -> exit({{:shutdown, "marked"}, {DBConnection.Holder, :checkout, ["marked"]}}) end

    log =
      capture_log(fn ->
        first = Task.async(fn -> Writer.run(exits, server: @writer) end)
        wait_for_intent(writer, first.pid, 200)
        second = Task.async(fn -> Writer.run(fn -> {:ok, :done} end, server: @writer) end)
        wait_for_intent(writer, second.pid, 200)
        :ok = :sys.resume(writer)
        assert Task.await(first) == {:error, :journal_unavailable}
        assert Task.await(second) == {:ok, :done}
      end)

    assert Process.whereis(@writer) == writer
    assert log =~ "Journal write failed with an exit in DBConnection.Holder.checkout"
    refute log =~ "marked"
  end

  test "each refusal without a decision of the job says why" do
    run = fn opts -> Writer.run(fn -> {:ok, :never} end, [server: @writer] ++ opts) end
    slow = occupy(400)
    late = capture_log(fn -> run.(start_within: 100, timeout: 1_000) end)
    assert late =~ "Journal write refused: the writer was busy until its start deadline"
    assert Task.await(slow) == {:ok, :slow}

    slow = occupy(400)
    timeout = capture_log(fn -> run.(start_within: 100, timeout: 200) end)
    assert timeout =~ "Journal write refused: the writer did not answer in time"
    assert Task.await(slow) == {:ok, :slow}

    :ok = stop_supervised(Writer)
    gone = capture_log(fn -> assert {:error, :journal_unavailable} = run.([]) end)
    assert gone =~ "Journal write refused: the writer is not running"
  end

  test "the writer rechecks the journal clock before pruning and claiming" do
    time = now()
    assert {:ok, _} = Journal.append(%{kind: "later"}, now: time + 30_001)
    assert {:error, :clock_unreliable} = admit(assertion_id(), now: time)
    assert Repo.aggregate(AssertionUse, :count) == 0
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "the call timeout must exceed the start deadline" do
    for opts <- [[start_within: 1_000, timeout: 1_000], [start_within: 0, timeout: 1_000]] do
      assert_raise ArgumentError, fn ->
        Writer.run(fn -> {:ok, :never} end, [server: @writer] ++ opts)
      end
    end
  end
end
