defmodule ExOS.Capability.Approval do
  @moduledoc "Projection of one local approval request, decision and consumption."
  use ExOS.Schema
  use Eventful.Transitable
  import Ecto.Changeset

  __MODULE__.CapabilityApprovals
  |> governs(:current_state, on: __MODULE__.Event, lock: :lock_version)

  schema "capability_approvals" do
    field :current_state, :string, default: "pending"
    field :lock_version, :integer, default: 1
    field :plan_sha256, :string
    field :issued_at, :integer
    field :expires_at, :integer
    field :approver_gateway, :string
    field :approver_principal, :string
    field :request_sequence, :integer
    field :decision_sequence, :integer
    field :expiry_sequence, :integer
    field :intent_sequence, :integer
  end

  @doc "The transition that a journal entry stands for, as for an execution."
  @spec event(String.t(), map()) :: String.t()
  def event("approval_decided", %{"decision" => "approve"}), do: "approve"
  def event("approval_decided", %{"decision" => "deny"}), do: "deny"
  def event("approval_expired", _), do: "expire"
  def event("capability_intent", _), do: "consume"
end
