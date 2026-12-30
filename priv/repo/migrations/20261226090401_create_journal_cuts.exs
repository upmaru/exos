defmodule ExOS.Repo.Migrations.CreateJournalCuts do
  use Ecto.Migration

  def up do
    # The evidence for each removed prefix: the manifest the host signed and the
    # acknowledgement of the gateway that verified it. Neither lies in the prefix.
    create table(:journal_cuts, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :sequence, :integer, null: false
      add :entry_hash, :text, null: false
      add :snapshot_sha256, :text, null: false
      add :manifest, :text, null: false
      add :acknowledgement, :text, null: false
    end

    create unique_index(:journal_cuts, [:sequence])

    # What must outlive the removed entries. The manifest binds a digest over all of it.
    create table(:journal_markers, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :sequence, :integer, null: false
      add :kind, :text, null: false
      add :gateway, :text
      add :key, :text
      add :code, :text
      # The whole entry, of what is still in force after it was removed.
      add :document, :text
    end

    create unique_index(:journal_markers, [:sequence])
    create index(:journal_markers, [:kind, :gateway, :key])

    for table <- ~w(journal_cuts journal_markers) do
      for operation <- ~w(update delete) do
        execute """
        CREATE TRIGGER #{table}_no_#{operation} BEFORE #{operation} ON #{table}
        BEGIN SELECT RAISE(ABORT, 'retained journal evidence is append-only'); END
        """
      end

      # INSERT OR REPLACE can bypass DELETE triggers. New evidence must describe
      # an entry that is still there to compare it with.
      hash = if table == "journal_cuts", do: " AND entry_hash = NEW.entry_hash", else: ""

      execute """
      CREATE TRIGGER #{table}_bound BEFORE INSERT ON #{table}
      WHEN EXISTS (SELECT 1 FROM #{table} WHERE id = NEW.id OR sequence = NEW.sequence)
        OR NOT EXISTS (SELECT 1 FROM journal_entries WHERE sequence = NEW.sequence#{hash})
      BEGIN SELECT RAISE(ABORT, 'retained journal evidence does not match its entry'); END
      """
    end

    # Entries leave only as part of a prefix whose cut is recorded.
    execute "DROP TRIGGER journal_entries_no_delete"

    execute """
    CREATE TRIGGER journal_entries_no_delete BEFORE DELETE ON journal_entries
    WHEN NOT EXISTS (SELECT 1 FROM journal_cuts WHERE sequence >= OLD.sequence)
    BEGIN SELECT RAISE(ABORT, 'journal entries are append-only'); END
    """

    # A dispatch ID stays used after its receipt has expired.
    execute """
    CREATE TRIGGER journal_entries_no_reuse BEFORE INSERT ON journal_entries
    WHEN NEW.kind = 'execution_recorded' AND EXISTS (
      SELECT 1 FROM journal_markers WHERE kind = 'dispatch' AND gateway = NEW.gateway
      AND key = json_extract(NEW.metadata, '$.dispatch_id'))
    BEGIN SELECT RAISE(ABORT, 'dispatch ID is already used'); END
    """

    # Foreign keys look up these columns for every entry a cut removes.
    create index(:executions, [:journal_sequence])

    for column <- ~w(request decision intent expiry) do
      create index(:capability_approvals, [:"#{column}_sequence"])
    end
  end

  def down do
    # Without its cut, a shortened chain cannot be verified again.
    execute fn ->
      %{rows: [[0]]} = repo().query!("SELECT count(*) FROM journal_cuts")
    end

    for column <- ~w(request decision intent expiry) do
      drop index(:capability_approvals, [:"#{column}_sequence"])
    end

    drop index(:executions, [:journal_sequence])
    execute "DROP TRIGGER journal_entries_no_reuse"
    execute "DROP TRIGGER journal_entries_no_delete"

    execute """
    CREATE TRIGGER journal_entries_no_delete BEFORE DELETE ON journal_entries
    BEGIN SELECT RAISE(ABORT, 'journal entries are append-only'); END
    """

    drop table(:journal_markers)
    drop table(:journal_cuts)
  end
end
