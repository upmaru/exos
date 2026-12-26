defmodule ExOS.Repo.Migrations.IndexExecutionOutput do
  use Ecto.Migration

  # The import key of spooled output. Each ordinal of an attempt enters the journal once.
  def up do
    execute """
    CREATE UNIQUE INDEX journal_output ON journal_entries(
      json_extract(metadata, '$.execution_id'), json_extract(metadata, '$.step_id'),
      json_extract(metadata, '$.attempt_id'), json_extract(metadata, '$.ordinal')
    ) WHERE json_extract(metadata, '$.ordinal') IS NOT NULL
    """
  end

  def down, do: execute("DROP INDEX journal_output")
end
