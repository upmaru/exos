defmodule ExOS.Journal.Legacy do
  @moduledoc """
  The execution and approval rows as the migration `extend_journal` finds them. It runs with
  the code of a later version, whose schemas no longer fit its tables. So their columns are
  fixed here and never change.
  """
  import Ecto.Query

  alias ExOS.Capability.Approval
  alias ExOS.Executions.Execution
  alias ExOS.Repo

  @executions ~w(id gateway principal target dispatch_id request_sha256 step_id operation_id
                 contract_version deadline stage outcome_code journal_sequence)a
  @approvals ~w(id plan_sha256 issued_at expires_at approver_gateway approver_principal decision
                request_sequence decision_sequence expiry_sequence intent_sequence)a

  def dispatch_id(id),
    do: Repo.one!(from x in "executions", where: x.id == ^id, select: x.dispatch_id)

  def issued_at(id),
    do: Repo.one!(from a in "capability_approvals", where: a.id == ^id, select: a.issued_at)

  @doc "Raises unless the stored row is what the journal gives for this record."
  def verify!(%Execution{} = record) do
    compare!("executions", @executions, Map.put(record, :stage, record.current_state))
  end

  def verify!(%Approval{} = record) do
    compare!("capability_approvals", @approvals, Map.put(record, :decision, decision(record)))
  end

  defp decision(%{current_state: "denied"}), do: "deny"
  defp decision(%{decision_sequence: nil}), do: nil
  defp decision(_), do: "approve"

  defp compare!(table, columns, expected) do
    stored = Repo.one!(from r in table, where: r.id == ^expected.id, select: map(r, ^columns))
    if stored != Map.take(expected, columns), do: raise("journal projection mismatch")
    :ok
  end
end
