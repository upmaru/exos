defmodule ExOS.Repo.Migrations.DropPrincipalsAndLifecycleEvents do
  use Ecto.Migration

  # The journal is the only history. It names the principal of every admitted request
  # and holds an entry for every transition.
  def up do
    execute(fn ->
      # No release ever moved a governed record, so nothing can have written an event.
      empty!("SELECT count(*) FROM lifecycle_events", "lifecycle_events holds events")

      # Admission added each principal in the transaction of its journal entry. Only a
      # cut can have removed that entry since.
      empty!(
        """
        SELECT count(*) FROM principals AS p WHERE p.key <> 'system:exos'
        AND NOT EXISTS (SELECT 1 FROM journal_cuts)
        AND NOT EXISTS (SELECT 1 FROM journal_entries AS e WHERE e.principal = p.key)
        """,
        "principals holds rows that no journal entry names"
      )
    end)

    drop table(:lifecycle_events)
    drop table(:principals)
  end

  # An earlier version adds the other principals again as they are admitted.
  def down do
    create table(:principals, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :key, :text, null: false
      add :kind, :text, null: false
      add :inserted_at, :text, null: false
      add :updated_at, :text, null: false
    end

    create unique_index(:principals, [:key])

    execute("""
    INSERT INTO principals (id, key, kind, inserted_at, updated_at)
    VALUES ('#{ExOS.UUIDv7.generate()}', 'system:exos', 'system',
            strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'), strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'))
    """)

    create table(:lifecycle_events, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :resource_id, :text, null: false
      add :actor_id, references(:principals, type: :text), null: false
      add :domain, :text, null: false
      add :name, :text, null: false
      add :metadata, :text, null: false
      add :inserted_at, :text, null: false
      add :updated_at, :text, null: false
    end

    create index(:lifecycle_events, [:domain, :resource_id, :inserted_at])

    for operation <- ~w(update delete) do
      execute("""
      CREATE TRIGGER lifecycle_events_no_#{operation} BEFORE #{operation} ON lifecycle_events
      BEGIN SELECT RAISE(ABORT, 'lifecycle events are append-only'); END
      """)
    end

    execute("""
    CREATE TRIGGER lifecycle_events_no_replace BEFORE INSERT ON lifecycle_events
    WHEN EXISTS (SELECT 1 FROM lifecycle_events WHERE id = NEW.id)
    BEGIN SELECT RAISE(ABORT, 'lifecycle events are append-only'); END
    """)
  end

  defp empty!(sql, found) do
    case repo().query!(sql) do
      %{rows: [[0]]} -> :ok
      %{rows: [[count]]} -> raise "Kept both tables: #{found} (#{count})"
    end
  end
end
