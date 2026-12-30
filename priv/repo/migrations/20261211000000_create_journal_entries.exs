defmodule ExOS.Repo.Migrations.CreateJournalEntries do
  use Ecto.Migration

  def up do
    create table(:journal_entries, primary_key: false, options: "STRICT") do
      add :sequence, :integer, primary_key: true
      add :recorded_at, :integer, null: false
      add :kind, :text, null: false
      add :target, :text
      # One name within the target, or null for an entry that belongs to none.
      add :namespace, :text
      add :principal, :text
      add :gateway, :text
      add :metadata, :text, null: false

      # Sealed content arrives with add-execution-journal (#9 task 2.2); only its digest is chained.
      add :content_sha256, :text
      add :previous_hash, :text, null: false
      add :entry_hash, :text, null: false
    end

    create index(:journal_entries, [:kind, :sequence])
    create index(:journal_entries, [:target, :namespace, :sequence])

    # Entries are append-only. Retention (#9 task 5.2) will prune content through a
    # dedicated, journaled path rather than by lifting these triggers.
    execute """
    CREATE TRIGGER journal_entries_no_update BEFORE UPDATE ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'journal entries are append-only'); END
    """

    execute """
    CREATE TRIGGER journal_entries_no_delete BEFORE DELETE ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'journal entries are append-only'); END
    """

    create table(:assertion_uses, primary_key: false, options: "STRICT") do
      add :gateway, :text, null: false, primary_key: true
      add :assertion_id, :text, null: false, primary_key: true
      add :expires_at, :integer, null: false
      add :journal_sequence, :integer, null: false
    end

    create index(:assertion_uses, [:expires_at])
  end

  def down do
    drop table(:assertion_uses)
    execute "DROP TRIGGER journal_entries_no_delete"
    execute "DROP TRIGGER journal_entries_no_update"
    drop table(:journal_entries)
  end
end
