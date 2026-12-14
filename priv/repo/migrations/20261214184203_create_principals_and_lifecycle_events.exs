defmodule ExOS.Repo.Migrations.CreatePrincipalsAndLifecycleEvents do
  use Ecto.Migration

  def up do
    create table(:principals, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :key, :text, null: false
      add :kind, :text, null: false
      add :inserted_at, :text, null: false
      add :updated_at, :text, null: false
    end

    create unique_index(:principals, [:key])

    execute """
    INSERT INTO principals (id, key, kind, inserted_at, updated_at)
    VALUES ('#{ExOS.UUIDv7.generate()}', 'system:exos', 'system',
            strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'), strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'))
    """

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
      execute """
      CREATE TRIGGER lifecycle_events_no_#{operation} BEFORE #{operation} ON lifecycle_events
      BEGIN SELECT RAISE(ABORT, 'lifecycle events are append-only'); END
      """
    end

    # SQLite REPLACE can delete a conflicting row without running delete triggers.
    execute """
    CREATE TRIGGER lifecycle_events_no_replace BEFORE INSERT ON lifecycle_events
    WHEN EXISTS (SELECT 1 FROM lifecycle_events WHERE id = NEW.id)
    BEGIN SELECT RAISE(ABORT, 'lifecycle events are append-only'); END
    """
  end

  def down do
    drop table(:lifecycle_events)
    drop table(:principals)
  end
end
