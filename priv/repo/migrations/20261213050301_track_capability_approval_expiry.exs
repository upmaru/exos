defmodule ExOS.Repo.Migrations.TrackCapabilityApprovalExpiry do
  use Ecto.Migration

  def change do
    alter table(:capability_approvals) do
      add :expiry_sequence, references(:journal_entries, column: :sequence, type: :integer)
    end
  end
end
