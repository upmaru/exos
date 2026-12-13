defmodule ExOS.Executions.Execution do
  @moduledoc "A receipt for a single dispatch. No provider has been invoked at this stage."
  use ExOS.Schema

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
    field :journal_sequence, :integer
  end
end
