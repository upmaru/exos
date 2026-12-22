defmodule ExOS.Executions.Execution do
  @moduledoc "Durable metadata for a single dispatch. Payloads never enter the receipt."
  use ExOS.Schema
  import Ecto.Query

  alias ExOS.Repo

  schema "executions" do
    field :gateway, :string
    field :principal, :string
    field :target, :string
    field :dispatch_id, :string
    field :request_sha256, :string
    field :step_id, :string
    field :operation_id, :string
    field :contract_version, :string
    field :deadline, :integer
    field :stage, :string, default: "recorded"
    field :outcome_code, :string
    field :result, :map, virtual: true
    field :journal_sequence, :integer
  end

  @doc false
  # Run inside the journal writer transaction, including during restart
  # reconciliation. A terminal receipt can never authorize another intent.
  def project(entry, %{"execution_id" => id} = metadata) do
    query =
      from e in __MODULE__,
        where:
          e.id == ^id and e.gateway == ^entry.gateway and e.target == ^entry.target and
            e.principal == ^entry.principal

    {claim, stage, code} = transition(query, entry.kind, metadata)

    case Repo.update_all(claim,
           set: [stage: stage, outcome_code: code, journal_sequence: entry.sequence]
         ) do
      {1, _} -> :ok
      _ -> {:error, :journal_unavailable}
    end
  end

  def project(_, _), do: :ok

  defp transition(query, "capability_intent", %{
         "operation_id" => op,
         "contract_version" => version
       }) do
    claim =
      where(
        query,
        [e],
        e.stage == "recorded" and e.operation_id == ^op and e.contract_version == ^version
      )

    {claim, "running", nil}
  end

  defp transition(query, "capability_denied", %{"code" => code}) do
    {where(query, [e], e.stage == "recorded"), "denied", code}
  end

  defp transition(query, "capability_outcome", %{"intent_sequence" => seq, "code" => code}) do
    claim = where(query, [e], e.stage == "running" and e.journal_sequence == ^seq)

    {claim, outcome_stage(code), if(code == "revoked", do: "unavailable", else: code)}
  end

  @doc false
  def outcome_stage("ok"), do: "succeeded"
  def outcome_stage("revoked"), do: "denied"
  def outcome_stage("indeterminate"), do: "indeterminate"
  def outcome_stage(_), do: "failed"
end
