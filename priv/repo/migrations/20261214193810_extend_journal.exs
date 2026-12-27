defmodule ExOS.Repo.Migrations.ExtendJournal do
  use Ecto.Migration

  def up do
    for key <- ~w(execution_id approval_id) do
      execute """
      CREATE INDEX journal_#{key} ON journal_entries(json_extract(metadata, '$.#{key}'), sequence)
      """
    end

    execute """
    CREATE UNIQUE INDEX journal_dispatch ON journal_entries(gateway, json_extract(metadata, '$.dispatch_id'))
    WHERE kind = 'execution_recorded'
    """

    # INSERT OR REPLACE can bypass DELETE triggers on SQLite connections
    # without recursive_triggers.
    execute """
    CREATE TRIGGER journal_entries_no_replace BEFORE INSERT ON journal_entries
    WHEN EXISTS (SELECT 1 FROM journal_entries WHERE sequence = NEW.sequence)
      OR (NEW.kind = 'execution_recorded' AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind = 'execution_recorded'
        AND gateway = NEW.gateway
        AND json_extract(metadata, '$.dispatch_id') = json_extract(NEW.metadata, '$.dispatch_id')))
      OR (NEW.kind = 'capability_outcome' AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind = 'capability_outcome'
        AND json_extract(metadata, '$.intent_sequence') = json_extract(NEW.metadata, '$.intent_sequence')))
    BEGIN SELECT RAISE(ABORT, 'journal entries are append-only'); END
    """

    create table(:journal_checkpoints, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :host, :text, null: false
      add :document, :text, null: false
    end

    create unique_index(:journal_checkpoints, [:host])
  end

  def down do
    drop table(:journal_checkpoints)
    execute "DROP TRIGGER journal_entries_no_replace"
    execute "DROP INDEX journal_dispatch"
    execute "DROP INDEX journal_approval_id"
    execute "DROP INDEX journal_execution_id"
  end
end
