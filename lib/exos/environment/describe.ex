defmodule ExOS.Environment.Describe do
  @moduledoc "Read the selected environment and project its currently permitted operations."
  @behaviour ExOS.Capability

  alias ExOS.Environment

  @impl true
  def descriptor do
    id = %{"type" => "string", "maxLength" => 128}
    label = %{"type" => "string", "maxLength" => 16}

    %{
      operation_id: "environment.describe",
      contract_version: "1",
      description: "Inspect an authorized environment and its supported operations.",
      usage:
        "Pass environment from environment.list. Readiness is advisory. Search each operation for its current contract.",
      input_schema: Environment.object(%{"environment" => id}),
      result_schema:
        Environment.object(%{
          "environment" => id,
          "os" => label,
          "architecture" => label,
          "kind" => label,
          "ready" => %{"type" => "boolean"},
          "operations" => Environment.identifiers()
        }),
      resource_fields: ["environment"],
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
  def execute(caller, %{"environment" => id}) do
    with {:ok, entries} <- Environment.inventory(caller.target),
         {:ok, entry} <- Map.fetch(entries, id) do
      {:ok,
       %{
         "environment" => id,
         "os" => entry.os,
         "architecture" => entry.architecture,
         "kind" => entry.kind,
         "ready" => entry.ready,
         "operations" => Environment.operations(caller, id, entry.operations)
       }}
    else
      _ -> {:error, :unavailable}
    end
  end
end
