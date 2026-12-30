defmodule ExOS.Repo.Migrations.CreateApprovedNormals do
  use Ecto.Migration

  @agent [:gateway, :principal, :target, :namespace, :operation]

  def change do
    # One row for each revision. The sequences are no references: the entry of an active
    # normal can leave the journal, and then only its marker has the content.
    create table(:approved_normals, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :gateway, :text, null: false
      add :principal, :text, null: false
      add :target, :text, null: false
      add :namespace, :text, null: false
      add :operation, :text, null: false
      add :revision, :integer, null: false
      add :instance, :text, null: false
      add :namespace_total, :text, null: false
      add :digest, :text, null: false
      add :owner_gateway, :text, null: false
      add :owner_principal, :text, null: false
      add :set_sequence, :integer, null: false
      add :ended_sequence, :integer
      add :current_state, :text, null: false, default: "active"
      add :lock_version, :integer, null: false, default: 1
    end

    create unique_index(:approved_normals, @agent,
             where: "current_state = 'active'",
             name: :approved_normals_active
           )

    create unique_index(:approved_normals, @agent ++ [:revision])

    # A normal is checked against its entries at each read.
    create index(:journal_entries, [:target, :namespace, :sequence],
             where: "kind = 'normal'",
             name: :journal_normals
           )
  end
end
