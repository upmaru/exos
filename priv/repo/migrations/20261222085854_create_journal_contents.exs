defmodule ExOS.Repo.Migrations.CreateJournalContents do
  use Ecto.Migration

  def up do
    # Sealed envelopes only. The entry chains the digest, length and key ID.
    create table(:journal_contents, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true

      add :journal_sequence,
          references(:journal_entries, column: :sequence, type: :integer),
          null: false

      add :sealed, :text, null: false
    end

    create unique_index(:journal_contents, [:journal_sequence])

    execute """
    CREATE TRIGGER journal_contents_no_update BEFORE UPDATE ON journal_contents
    BEGIN SELECT RAISE(ABORT, 'journal contents are append-only'); END
    """

    # Retention (add-execution-journal task 5.2) prunes through its own journaled path.
    execute """
    CREATE TRIGGER journal_contents_no_delete BEFORE DELETE ON journal_contents
    BEGIN SELECT RAISE(ABORT, 'journal contents are append-only'); END
    """

    # INSERT OR REPLACE can bypass DELETE triggers. Also refuse content that
    # its entry does not name, since only the entry is covered by the chain.
    execute """
    CREATE TRIGGER journal_contents_bound BEFORE INSERT ON journal_contents
    WHEN EXISTS (SELECT 1 FROM journal_contents
        WHERE id = NEW.id OR journal_sequence = NEW.journal_sequence)
      OR NOT EXISTS (SELECT 1 FROM journal_entries WHERE sequence = NEW.journal_sequence
        AND json_extract(metadata, '$.content.id') = NEW.id)
    BEGIN SELECT RAISE(ABORT, 'journal content does not match its entry'); END
    """
  end

  def down, do: drop(table(:journal_contents))
end
