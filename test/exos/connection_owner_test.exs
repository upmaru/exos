defmodule ExOS.ConnectionOwnerTest do
  @moduledoc """
  How a database test ends. A process of ExOS may still have a write to make then. If the
  connection is rolled back in the middle of it, the rest of the write is committed for good,
  or the journal writer ends and the next test loses its first write.
  """
  use ExUnit.Case

  alias Ecto.Adapters.SQL.Sandbox
  alias ExOS.{DataCase, Repo}
  alias ExOS.Journal.Writer

  test "a test gives its connection back when the writer is between two jobs" do
    owner = DataCase.start_owner(shared: true)
    # A failure before the end of the test must not leave the connection to the next one.
    on_exit(fn -> if Process.alive?(owner), do: DataCase.stop_owner(owner, shared: true) end)
    test = self()
    writer = Process.whereis(Writer)

    job =
      Task.async(fn ->
        Writer.run(fn ->
          insert(1)
          send(test, :half)

          receive do
            :finish -> {:ok, insert(2) && :whole}
          after
            2_000 -> {:error, :test_timeout}
          end
        end)
      end)

    assert_receive :half, 5_000
    stop = Task.async(fn -> DataCase.stop_owner(owner, shared: true) end)
    await_suspend(writer, stop, 200)
    assert Process.alive?(owner)
    send(writer, :finish)
    assert Task.await(job) == {:ok, :whole}
    assert Task.await(stop) == :ok

    refute Process.alive?(owner)
    assert Process.whereis(Writer) == writer
    assert {:error, :journal_unavailable} = Writer.run(fn -> {:ok, insert(3)} end)
    count = fn -> Repo.query!("SELECT count(*) FROM assertion_uses").rows end
    assert Sandbox.unboxed_run(Repo, count) == [[0]]
  end

  defp insert(n) do
    Repo.query!(
      "INSERT INTO assertion_uses (gateway, assertion_id, expires_at, journal_sequence) " <>
        "VALUES ('macus', ?, 1, 1)",
      ["owner-test-#{n}"]
    )
  end

  # Until the end of the test waits for the writer.
  defp await_suspend(_, _, 0), do: flunk("the end of the test did not wait for the writer")

  defp await_suspend(writer, stop, attempts) do
    {:messages, messages} = Process.info(writer, :messages)

    unless Enum.any?(messages, &match?({:system, {pid, _}, :suspend} when pid == stop.pid, &1)) do
      Process.sleep(5)
      await_suspend(writer, stop, attempts - 1)
    end
  end
end
