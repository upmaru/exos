defmodule ExOS.Capability.Approval.CapabilityApprovals do
  @moduledoc "How an approval changes state. It can be used once."
  use Eventful.Transition, repo: ExOS.Repo
  @behaviour Eventful.Handler

  alias ExOS.Capability.Approval

  Approval
  |> transition([from: "pending", to: "approved", via: "approve"], fn changes ->
    transit(changes)
  end)

  Approval
  |> transition([from: "pending", to: "denied", via: "deny"], fn changes -> transit(changes) end)

  Approval
  |> transition([from: "pending", to: "expired", via: "expire"], fn changes ->
    transit(changes)
  end)

  Approval
  |> transition([from: "approved", to: "expired", via: "expire"], fn changes ->
    transit(changes)
  end)

  Approval
  |> transition([from: "approved", to: "consumed", via: "consume"], fn changes ->
    transit(changes)
  end)
end
