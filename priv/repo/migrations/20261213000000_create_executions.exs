defmodule ExOS.Repo.Migrations.CreateExecutions do
  use Ecto.Migration

  def change do
    create table(:executions, primary_key: false, options: "STRICT") do
      add :id, :text, primary_key: true
      add :gateway, :text, null: false
      add :principal, :text, null: false
      add :target, :text, null: false
      add :namespace, :text
      add :dispatch_id, :text, null: false
      add :request_sha256, :text, null: false
      add :step_id, :text, null: false
      add :operation_id, :text, null: false
      add :contract_version, :text, null: false
      add :deadline, :integer, null: false
      add :current_state, :text, null: false, default: "recorded"
      add :lock_version, :integer, null: false, default: 1
      add :outcome_code, :text
      add :reason, :text
      add :governed, :text

      add :journal_sequence, references(:journal_entries, column: :sequence, type: :integer),
        null: false

      # Of a step that was admitted: its intent, and what the backend calls the work.
      add :intent_sequence, references(:journal_entries, column: :sequence, type: :integer)
      add :native_operation_id, :text
    end

    # The few that may still be running at a provider, or whose end is not known.
    create index(:executions, [:intent_sequence],
             where: "current_state = 'running'",
             name: :executions_running
           )

    create index(:executions, [:intent_sequence],
             where: "current_state = 'indeterminate'",
             name: :executions_indeterminate
           )

    create unique_index(:executions, [:gateway, :dispatch_id])
  end
end
