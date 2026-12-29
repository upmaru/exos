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

    # One outcome for each admission, or one opening, one closing and each part of a stream.
    execute """
    CREATE UNIQUE INDEX journal_routed ON journal_entries(
      json_extract(metadata, '$.admission_sequence'), ifnull(json_extract(metadata, '$.event'), ''),
      ifnull(json_extract(metadata, '$.number'), 0))
    WHERE kind IN ('routed_outcome', 'routed_stream')
    """

    execute """
    CREATE INDEX journal_routed_gaps ON journal_entries(
      json_extract(metadata, '$.provider'), json_extract(metadata, '$.first_sequence'))
    WHERE kind = 'journal' AND json_extract(metadata, '$.event') = 'routed_gap'
    """

    # Each start of a provider once, however often it reports it.
    execute """
    CREATE UNIQUE INDEX journal_routed_starts ON journal_entries(
      json_extract(metadata, '$.provider'), json_extract(metadata, '$.start'))
    WHERE kind = 'journal' AND json_extract(metadata, '$.event') = 'routed_start'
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
      OR (NEW.kind = 'capability_reconciled' AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind = 'capability_reconciled'
        AND json_extract(metadata, '$.intent_sequence') = json_extract(NEW.metadata, '$.intent_sequence')))
      OR (NEW.kind IN ('routed_outcome', 'routed_stream') AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind IN ('routed_outcome', 'routed_stream')
        AND json_extract(metadata, '$.admission_sequence') = json_extract(NEW.metadata, '$.admission_sequence')
        AND ifnull(json_extract(metadata, '$.event'), '') = ifnull(json_extract(NEW.metadata, '$.event'), '')
        AND ifnull(json_extract(metadata, '$.number'), 0) = ifnull(json_extract(NEW.metadata, '$.number'), 0)))
      OR (NEW.kind = 'journal' AND json_extract(NEW.metadata, '$.event') = 'routed_start' AND EXISTS (
        SELECT 1 FROM journal_entries WHERE kind = 'journal'
        AND json_extract(metadata, '$.event') = 'routed_start'
        AND json_extract(metadata, '$.provider') = json_extract(NEW.metadata, '$.provider')
        AND json_extract(metadata, '$.start') = json_extract(NEW.metadata, '$.start')))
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
    execute "DROP INDEX journal_routed_starts"
    execute "DROP INDEX journal_routed_gaps"
    execute "DROP INDEX journal_routed"
    execute "DROP INDEX journal_dispatch"
    execute "DROP INDEX journal_approval_id"
    execute "DROP INDEX journal_execution_id"
  end
end
