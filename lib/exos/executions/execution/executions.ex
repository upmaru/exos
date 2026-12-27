defmodule ExOS.Executions.Execution.Executions do
  @moduledoc "How an execution changes state. A finished one never changes again."
  use Eventful.Transition, repo: ExOS.Repo
  @behaviour Eventful.Handler

  alias ExOS.Executions.Execution

  Execution
  |> transition([from: "recorded", to: "running", via: "dispatch"], fn changes ->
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
