defmodule ExOS.Git.Version do
  @moduledoc "Report the pinned Git selection available to this profile's adapter."
  @behaviour ExOS.Capability

  @impl true
  def descriptor do
    %{
      operation_id: "git.version",
      contract_version: "1",
      description: "Read the Git adapter's active package version, generation and pin.",
      input_schema: schema(%{"profile" => 128}),
      result_schema: schema(%{"version" => 128, "generation" => 64, "pin" => 64}),
      permissions: ["git.version"],
      resource_fields: ["profile"],
      namespace_field: nil,
      effects: :read_only,
      idempotent: true,
      failure_codes: [:unavailable],
      approval: :none,
      rollback: :not_applicable
    }
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "properties" =>
        Map.new(fields, fn {key, max} -> {key, %{"type" => "string", "maxLength" => max}} end),
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
  end

  @impl true
  def execute(%{package: package}, _) do
    {:ok,
     %{"version" => package.version, "generation" => package.generation, "pin" => package.pin}}
  end
end
