defmodule ExOS.Repo.Migrations.CreatePolicyInstallations do
  use Ecto.Migration

  def change do
    create table(:policy_installations, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :mode, :text, null: false
      add :issuer, :text, null: false
      add :target, :text, null: false
      # 0 outside enrolled mode, so a unique index and a comparison need no NULL case.
      add :generation, :integer, null: false
      add :clock_high_water, :integer, null: false
      add :clock_suspect, :integer, null: false, default: 0
      add :refresh_required, :integer, null: false, default: 0
      add :started_at, :integer, null: false
      add :ended_at, :integer
      add :current_state, :text, null: false, default: "active"
      add :lock_version, :integer, null: false, default: 1
    end

    # At most one installation is in force.
    create unique_index(:policy_installations, ["(ended_at IS NULL)"],
             where: "ended_at IS NULL",
             name: :policy_installations_open_index
           )

    create table(:policy_revisions, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :installation_id, references(:policy_installations, type: :text), null: false
      add :kind, :text, null: false
      add :issuer, :text, null: false
      add :target, :text, null: false
      add :generation, :integer, null: false
      add :revision, :integer, null: false
      add :digest, :text, null: false
      add :expires_at, :integer
      add :document, :text, null: false
      add :key_id, :text
      add :signature, :text
      add :activated_at, :integer, null: false
    end

    create unique_index(:policy_revisions, [:installation_id, :kind, :revision])
    create index(:policy_revisions, [:kind, :target, :generation, :revision])
  end
end
