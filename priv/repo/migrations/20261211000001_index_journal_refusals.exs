defmodule ExOS.Repo.Migrations.IndexJournalRefusals do
  use Ecto.Migration

  # ExOS.Journal.refuse/2 journals at most one refusal per gateway, assertion ID and
  # code. This partial expression index answers that lookup; its expressions must
  # match the query in ExOS.Journal exactly.
  def up do
    execute """
    CREATE INDEX journal_entries_refusals ON journal_entries (
      gateway,
      json_extract(metadata, '$.assertion_id'),
      json_extract(metadata, '$.code')
    ) WHERE kind = 'refusal'
    """
  end

  def down do
    execute "DROP INDEX journal_entries_refusals"
  end
end
