defmodule ExOS.Repo.Migrations.IndexCapabilityAudit do
  use Ecto.Migration

  def up do
    execute """
    CREATE INDEX IF NOT EXISTS journal_entries_correlation ON journal_entries (
      target, json_extract(metadata, '$.correlation_id'), sequence
    ) WHERE json_extract(metadata, '$.correlation_id') IS NOT NULL
    """
  end

  def down do
    execute "DROP INDEX journal_entries_correlation"
  end
end
