defmodule ExOS.Lifecycle.MigrationTest do
  use ExOS.DataCase

  alias ExOS.{Journal, OldDatabase, UUIDv7}

  @moduletag :tmp_dir
  @before 20_261_226_093_740
  @now "2026-12-27T00:00:00.000000Z"

  defp principal(key, kind \\ "agent") do
    id = UUIDv7.generate()

    OldDatabase.insert("principals", %{
      id: id,
      key: key,
      kind: kind,
      inserted_at: @now,
      updated_at: @now
    })

    id
  end

  test "a host that admitted requests loses both tables and no history", %{tmp_dir: dir} do
    OldDatabase.at(dir, @before, fn ->
      principal("owner", "owner")
      principal("agent:pi")
      OldDatabase.append("routed_request", %{})
      OldDatabase.append("routed_request", %{}, %{principal: "agent:pi"})
      entries = Repo.query!("SELECT * FROM journal_entries").rows

      OldDatabase.migrate()
      assert OldDatabase.tables() -- ["principals", "lifecycle_events"] == OldDatabase.tables()
      assert Repo.query!("SELECT * FROM journal_entries").rows == entries
      assert Journal.verify_chain() == {:ok, 2}
    end)
  end

  test "an event stops the migration and stays", %{tmp_dir: dir} do
    OldDatabase.at(dir, @before, fn ->
      %{rows: [[system]]} = Repo.query!("SELECT id FROM principals")

      OldDatabase.insert("lifecycle_events", %{
        id: UUIDv7.generate(),
        resource_id: UUIDv7.generate(),
        actor_id: system,
        domain: "steps",
        name: "dispatch",
        metadata: "{}",
        inserted_at: @now,
        updated_at: @now
      })

      assert_raise RuntimeError, ~r/lifecycle_events holds events \(1\)/, &OldDatabase.migrate/0
      assert %{rows: [["dispatch"]]} = Repo.query!("SELECT name FROM lifecycle_events")
      assert %{rows: [["system:exos"]]} = Repo.query!("SELECT key FROM principals")
    end)
  end

  test "a principal that no entry names stops it too, unless a cut removed the entry", %{
    tmp_dir: dir
  } do
    OldDatabase.at(dir, @before, fn ->
      principal("agent:unknown")
      sequence = OldDatabase.append("routed_request", %{})
      message = ~r/principals holds rows that no journal entry names \(1\)/
      assert_raise RuntimeError, message, &OldDatabase.migrate/0
      assert %{rows: [[2]]} = Repo.query!("SELECT count(*) FROM principals")

      %{rows: [[hash]]} = Repo.query!("SELECT entry_hash FROM journal_entries")

      OldDatabase.insert("journal_cuts", %{
        id: UUIDv7.generate(),
        sequence: sequence,
        entry_hash: hash,
        snapshot_sha256: hash,
        manifest: "{}",
        acknowledgement: "{}"
      })

      OldDatabase.migrate()
      refute "principals" in OldDatabase.tables()
    end)
  end

  test "the previous version finds its tables again after a rollback", %{tmp_dir: dir} do
    OldDatabase.at(dir, @before, fn ->
      schema = fn ->
        Repo.query!("""
        SELECT type, name, sql FROM sqlite_master
        WHERE tbl_name IN ('principals', 'lifecycle_events') ORDER BY name
        """).rows
      end

      original = schema.()
      OldDatabase.migrate()
      assert schema.() == []
      OldDatabase.rollback(20_261_227_100_019)
      assert schema.() == original

      assert %{rows: [["system:exos", "system"]]} =
               Repo.query!("SELECT key, kind FROM principals")
    end)
  end
end
