defmodule ExOS.Journal.WriterTest do
  use ExOS.DataCase

  alias ExOS.Journal
  alias ExOS.Journal.{AssertionUse, Entry, Writer}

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
      %{gateway: "macus", assertion_id: id, expires_at: now() + 60_000},
      %{kind: "routed_request", gateway: "macus", principal: "owner"},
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
