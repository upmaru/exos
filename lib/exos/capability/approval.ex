defmodule ExOS.Capability.Approval do
  @moduledoc "Projection of one local approval request, decision and consumption."
  use ExOS.Schema

  schema "capability_approvals" do
    field :plan_sha256, :string
    field :issued_at, :integer
    field :expires_at, :integer
    field :approver_gateway, :string
    field :approver_principal, :string
    field :decision, :string
    field :request_sequence, :integer
    field :decision_sequence, :integer
    field :expiry_sequence, :integer
    field :intent_sequence, :integer
  end
end
