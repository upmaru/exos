defmodule ExOS.Catalog.Document do
  @moduledoc "Project validated capability descriptors into the Tama operations profile."

  def build(descriptors) do
    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "ExOS capabilities", "version" => "1"},
      "x-tama-profile" => "tama-operations/2",
      "x-tama-source" => "exos",
      "paths" => Map.new(descriptors, &path/1)
    }
  end

  def public(descriptor), do: Map.put_new_lazy(descriptor, :usage, fn -> usage(descriptor) end)

  defp usage(d) do
    approval =
      if d.approval == :required, do: " Obtain approval for the exact input first.", else: ""

    "Call #{d.operation_id} with contract version #{d.contract_version} and an input object matching input_schema." <>
      approval
  end

  defp path(descriptor) do
    d = public(descriptor)
    id = index_id(d.operation_id)

    operation = %{
      "operationId" => id,
      "summary" => String.slice(d.operation_id, 0, 120),
      "description" => "#{d.operation_id} #{d.description}\n#{d.usage}",
      # Only the host can derive this per-operation scope from a complete
      # policy binding. Raw gateway scopes never enter the index query.
      "x-tama-scopes" => [d.operation_id],
      "x-tama-destructive" => d.effects == :destructive,
      "requestBody" => %{"required" => true, "content" => content(d.input_schema)},
      "responses" => %{
        "200" => %{"description" => "Result", "content" => content(d.result_schema)}
      }
    }

    {"/operations/" <> id, %{"post" => operation}}
  end

  # ExOS also permits hyphens, which the Dex profile rejects. A dotless
  # surrogate cannot collide with a native ExOS ID. Keep the original in
  # the searchable text and the visibility scope, never expose the surrogate.
  def index_id(id) do
    if String.contains?(id, "-"),
      do: "op_" <> Base.encode16(:crypto.hash(:sha256, id), case: :lower),
      else: id
  end

  defp content(schema), do: %{"application/json" => %{"schema" => schema}}
end
