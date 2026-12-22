defmodule ExOS.Repo.Migrations.IndexJournalClock do
  use Ecto.Migration

  def change do
    create index(:journal_entries, [:recorded_at])
  end
end
