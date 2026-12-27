defmodule ExOS.Repo.Migrations.GovernExistingRecords do
  use Ecto.Migration

  # The state of each row comes from what it already says, and its version is 1 plus the
  # number of its transitions. The journal is not touched, and each start compares the two.
  def up do
    rename table(:executions), :stage, to: :current_state

    for table <- [:executions, :policy_installations] do
      alter table(table) do
        add :lock_version, :integer, null: false, default: 1
      end
    end

    # A row points at its latest entry.
    execute """
    UPDATE executions SET lock_version = (
      SELECT CASE e.kind WHEN 'execution_recorded' THEN 1 WHEN 'capability_outcome' THEN 3 ELSE 2 END
      FROM journal_entries AS e WHERE e.sequence = executions.journal_sequence)
    """

    alter table(:capability_approvals) do
      add :current_state, :text, null: false, default: "pending"
      add :lock_version, :integer, null: false, default: 1
    end

    execute """
    UPDATE capability_approvals SET
      current_state = CASE
        WHEN intent_sequence IS NOT NULL THEN 'consumed'
        WHEN expiry_sequence IS NOT NULL THEN 'expired'
        WHEN decision = 'approve' THEN 'approved'
        WHEN decision = 'deny' THEN 'denied'
        ELSE 'pending' END,
      lock_version = 1 + (decision_sequence IS NOT NULL) + (expiry_sequence IS NOT NULL)
        + (intent_sequence IS NOT NULL)
    """

    alter table(:capability_approvals) do
      remove :decision
    end

    alter table(:policy_installations) do
      add :current_state, :text, null: false, default: "active"
    end

    execute """
    UPDATE policy_installations SET current_state = 'ended', lock_version = 2
    WHERE ended_at IS NOT NULL
    """

    views("current_state AS stage")
  end

  def down do
    alter table(:policy_installations) do
      remove :current_state
      remove :lock_version
    end

    alter table(:capability_approvals) do
      add :decision, :text
    end

    execute """
    UPDATE capability_approvals SET decision = CASE current_state WHEN 'denied' THEN 'deny' ELSE 'approve' END
    WHERE decision_sequence IS NOT NULL
    """

    alter table(:capability_approvals) do
      remove :current_state
      remove :lock_version
    end

    drop_views()

    alter table(:executions) do
      remove :lock_version
    end

    rename table(:executions), :current_state, to: :stage
    views("stage")
  end

  # Their columns keep the names that callers know.
  defp views(stage) do
    drop_views()

    execute """
    CREATE VIEW execution_steps AS
    SELECT id AS execution_id, step_id, operation_id, contract_version, #{stage}, outcome_code,
           journal_sequence FROM executions
    """

    execute """
    CREATE VIEW execution_receipts AS
    SELECT id AS execution_id, gateway, principal, target, dispatch_id, request_sha256,
           deadline, #{stage}, journal_sequence FROM executions
    """
  end

  defp drop_views do
    execute "DROP VIEW IF EXISTS execution_steps"
    execute "DROP VIEW IF EXISTS execution_receipts"
  end
end
