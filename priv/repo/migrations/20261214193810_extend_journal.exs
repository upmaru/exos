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
    WHERE kind IN ('execution_recorded', 'receipt_bound')
    """

    execute """
    CREATE INDEX journal_source ON journal_entries(json_extract(metadata, '$.source_sequence'))
    WHERE kind IN ('receipt_bound', 'approval_bound')
    """

    # INSERT OR REPLACE can bypass DELETE triggers on SQLite connections
    # without recursive_triggers.
    execute """
    CREATE TRIGGER journal_entries_no_replace BEFORE INSERT ON journal_entries
    WHEN EXISTS (SELECT 1 FROM journal_entries WHERE sequence = NEW.sequence)
      OR (NEW.kind IN ('execution_recorded', 'receipt_bound') AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind IN ('execution_recorded', 'receipt_bound')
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

    # The existing table is the single-step projection. Neither view has
    # independent mutable state or a second copy of the request.
    execute """
    CREATE VIEW execution_steps AS
    SELECT id AS execution_id, step_id, operation_id, contract_version, stage, outcome_code,
           journal_sequence FROM executions
    """

    execute """
    CREATE VIEW execution_receipts AS
    SELECT id AS execution_id, gateway, principal, target, dispatch_id, request_sha256,
           deadline, stage, journal_sequence FROM executions
    """

    # The migrator holds the write transaction before the writer is started.
    # A failed validation rolls back the indexes, bindings and migration version.
    execute fn -> ExOS.Journal.bind_legacy!() end
  end

  def down do
    drop table(:journal_checkpoints)
    execute "DROP VIEW execution_receipts"
    execute "DROP VIEW execution_steps"
    execute "DROP TRIGGER journal_entries_no_replace"
    execute "DROP INDEX journal_source"
    execute "DROP INDEX journal_dispatch"
    execute "DROP INDEX journal_approval_id"
    execute "DROP INDEX journal_execution_id"
    # A rollback cannot undo or rewrite a binding already in the chain.
  end
end
