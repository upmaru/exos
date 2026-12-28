defmodule ExOS.Repo.Migrations.PruneJournalContents do
  use Ecto.Migration

  def up do
    # Sealed bytes leave only in the transaction that journals their removal, whose
    # entry is then the latest one and names the range.
    execute "DROP TRIGGER journal_contents_no_delete"

    execute """
    CREATE TRIGGER journal_contents_no_delete BEFORE DELETE ON journal_contents
    WHEN NOT EXISTS (SELECT 1 FROM journal_entries
      WHERE sequence = (SELECT max(sequence) FROM journal_entries) AND kind = 'journal'
      AND json_extract(metadata, '$.event') = 'content_pruned'
      AND OLD.journal_sequence BETWEEN json_extract(metadata, '$.from')
        AND json_extract(metadata, '$.through'))
    BEGIN SELECT RAISE(ABORT, 'journal contents are append-only'); END
    """

    # Retention adds up sizes without reading the envelopes.
    execute """
    CREATE INDEX journal_contents_size ON journal_contents(journal_sequence, octet_length(sealed))
    """

    # Overdue work that never started. The approval has the expiry of a waiting write.
    execute "CREATE INDEX executions_recorded ON executions(deadline) WHERE current_state = 'recorded'"

    execute "CREATE INDEX executions_awaiting ON executions(id) WHERE current_state = 'awaiting_approval'"
  end

  def down do
    execute "DROP INDEX executions_awaiting"
    execute "DROP INDEX executions_recorded"
    execute "DROP INDEX journal_contents_size"
    execute "DROP TRIGGER journal_contents_no_delete"

    execute """
    CREATE TRIGGER journal_contents_no_delete BEFORE DELETE ON journal_contents
    BEGIN SELECT RAISE(ABORT, 'journal contents are append-only'); END
    """
  end
end
