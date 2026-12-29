defmodule ExOS.SharedConnectionTest do
  @moduledoc "What the tests expect of the one database connection that they share."
  use ExOS.DataCase

  # On a host four other connections still read while the writer works. Here all processes of
  # a test have one, so each has to get its turn, however long the one before it takes.
  test "a process waits for the connection that another one holds" do
    test = self()

    holder =
      Task.async(fn ->
        Repo.checkout(fn ->
          send(test, :held)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :held, 5_000
    reader = Task.async(fn -> Repo.query!("SELECT 1").rows end)
    # The pool looks for requests that wait too long once a second.
    assert Task.yield(reader, 1_200) == nil
    send(holder.pid, :release)
    assert Task.await(reader) == [[1]]
    assert Task.await(holder) == :ok
  end
end
