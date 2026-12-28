defmodule ExOS.Repo.Migrations.CreateCapabilityApprovals do
  use Ecto.Migration

  def change do
    create table(:capability_approvals, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :plan_sha256, :text, null: false
      add :issued_at, :integer, null: false
      add :expires_at, :integer, null: false
      add :approver_gateway, :text
      add :approver_principal, :text
      add :current_state, :text, null: false, default: "pending"
      add :lock_version, :integer, null: false, default: 1

      add :request_sequence, references(:journal_entries, column: :sequence, type: :integer),
        null: false

      add :decision_sequence, references(:journal_entries, column: :sequence, type: :integer)
      add :intent_sequence, references(:journal_entries, column: :sequence, type: :integer)
      add :expiry_sequence, references(:journal_entries, column: :sequence, type: :integer)
    end
  end
end
