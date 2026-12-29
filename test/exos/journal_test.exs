defmodule ExOS.JournalTest do
  use ExOS.DataCase

  import ExUnit.CaptureLog

  alias ExOS.Journal
  alias ExOS.Journal.Entry

  test "entries form a hash chain from the genesis hash" do
    {:ok, first} = Journal.append(%{kind: "refusal", metadata: %{"code" => "x"}}, now: 1_000)

    {:ok, second} =
      Journal.append(%{kind: "routed_request", principal: "owner", gateway: "macus"}, now: 2_000)

    assert first.sequence == 1
    assert first.previous_hash == String.duplicate("0", 64)
    assert second.sequence == 2
    assert second.previous_hash == first.entry_hash
    assert second.entry_hash == Journal.hash(second)
    assert Journal.verify_chain() == {:ok, 2}
    assert Journal.latest_recorded_at() == {:ok, 2_000}
  end

  test "a journal that cannot be read says only what kind of error it was" do
    delivery = %{gateway: "macus", id: "marked-id", sha256: "marked-digest"}
    Repo.query!("ALTER TABLE journal_entries RENAME TO away")

    for access <- [&Journal.latest_recorded_at/0, fn -> Journal.take_delivery(delivery, 1) end] do
      log = capture_log(fn -> assert access.() == {:error, :journal_unavailable} end)
      assert log =~ "Journal access failed with Exqlite.Error\n"
      refute log =~ ~r/marked|journal_entries/
    end
  end

  test "metadata is stored as canonical JSON" do
    {:ok, entry} = Journal.append(%{kind: "refusal", metadata: %{"z" => 1, "a" => ["b"]}})
    assert entry.metadata == ~s({"a":["b"],"z":1})
    assert Journal.metadata(entry) == %{"a" => ["b"], "z" => 1}
  end

  test "metadata outside canonical JSON is refused" do
    assert Journal.append(%{kind: "refusal", metadata: %{"x" => 1.5}}) ==
             {:error, :journal_unavailable}

    assert Repo.aggregate(Entry, :count) == 0
  end

  test "the database refuses updates and deletes" do
    {:ok, entry} = Journal.append(%{kind: "refusal"})

    assert_raise Exqlite.Error, ~r/append-only/, fn ->
      Repo.query!("UPDATE journal_entries SET kind = 'other' WHERE sequence = ?", [entry.sequence])
    end

    assert_raise Exqlite.Error, ~r/append-only/, fn ->
      Repo.query!("INSERT OR REPLACE INTO journal_entries SELECT * FROM journal_entries")
    end

    assert_raise Exqlite.Error, ~r/append-only/, fn ->
      Repo.query!("DELETE FROM journal_entries")
    end
  end

  test "a silently ignored append is unavailable" do
    Repo.query!(
      "CREATE TRIGGER ignore_write BEFORE INSERT ON journal_entries BEGIN SELECT RAISE(IGNORE); END"
    )

    assert {:error, :journal_unavailable} = Journal.append(%{kind: "refusal"})
    assert {:ok, 0} = Journal.verify_chain()
  end

  test "a rewritten entry breaks the chain" do
    {:ok, _} = Journal.append(%{kind: "refusal"})
    {:ok, _} = Journal.append(%{kind: "refusal"})
    Repo.query!("DROP TRIGGER journal_entries_no_update")
    Repo.query!("UPDATE journal_entries SET principal = 'mallory' WHERE sequence = 1")
    assert Journal.verify_chain() == {:error, {:broken_at, 1}}
  end

  test "appends fail closed when the writer is down" do
    :ok = Supervisor.terminate_child(ExOS.Supervisor, Journal.Writer)
    on_exit(fn -> Supervisor.restart_child(ExOS.Supervisor, Journal.Writer) end)
    assert Journal.append(%{kind: "refusal"}) == {:error, :journal_unavailable}
  end
end
