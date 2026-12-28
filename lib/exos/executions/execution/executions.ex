defmodule ExOS.Executions.Execution.Executions do
  @moduledoc """
  How an execution changes state. A finished one never changes again.

  Only a governed write waits for an approval, and only it can end as `not_submitted`
  after it was admitted, if ExOS stopped it before the provider was called.
  """
  use Eventful.Transition, repo: ExOS.Repo
  @behaviour Eventful.Handler

  alias ExOS.Executions.Execution

  Execution
  |> transition([from: "recorded", to: "awaiting_approval", via: "await"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "recorded", to: "running", via: "dispatch"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "awaiting_approval", to: "running", via: "dispatch"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "recorded", to: "denied", via: "refuse"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "recorded", to: "not_submitted", via: "expire"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "awaiting_approval", to: "not_submitted", via: "expire"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "recorded", to: "not_submitted", via: "withhold"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "awaiting_approval", to: "not_submitted", via: "withhold"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "running", to: "not_submitted", via: "void"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "running", to: "succeeded", via: "succeed"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "running", to: "denied", via: "revoke"], fn changes -> transit(changes) end)

  Execution
  |> transition([from: "running", to: "indeterminate", via: "lose"], fn changes ->
    transit(changes)
  end)

  Execution
  |> transition([from: "running", to: "failed", via: "fail"], fn changes -> transit(changes) end)
end
