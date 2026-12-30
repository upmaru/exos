defmodule ExOS.Environment.List do
  @moduledoc "List configured IDs with a live environment.describe grant on this host."
  @behaviour ExOS.Capability

  alias ExOS.Environment

  @impl true
  def descriptor do
    %{
      operation_id: "environment.list",
      contract_version: "1",
      description: "List authorized execution environments on the selected host.",
      usage: "Pass an empty object. Use environment.describe with a returned environment ID.",
      input_schema: Environment.object(%{}),
      result_schema: Environment.object(%{"environments" => Environment.identifiers()}),
      resource_fields: [],
      namespace_field: nil,
      permissions: ["environment.read"],
      effects: :read_only,
      approval: :none,
      idempotent: true,
      failure_codes: [:unavailable],
      rollback: :not_applicable
    }
  end

  @impl true
  def execute(caller, _) do
    with {:ok, entries} <- Environment.inventory(caller.target) do
      {:ok, %{"environments" => Environment.visible_ids(caller, entries)}}
    end
  end
end
