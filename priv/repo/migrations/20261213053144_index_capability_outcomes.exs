defmodule ExOS.Repo.Migrations.IndexCapabilityOutcomes do
  use Ecto.Migration

  def up do
    execute """
    CREATE UNIQUE INDEX journal_capability_outcomes
    ON journal_entries (json_extract(metadata, '$.intent_sequence'))
    WHERE kind = 'capability_outcome'
    """
  end

  def down do
    execute "DROP INDEX journal_capability_outcomes"
  end
end
