defmodule ExOS.Catalog.Document do
  @moduledoc """
  Project validated capability descriptors and the contracts of providers into the Tama
  operations profile.
  """

  alias ExOS.Providers.{Contract, Reads}

  @failures [:not_found, :unavailable, :limit_exceeded, :failed]

  def build(descriptors) do
    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "ExOS capabilities", "version" => "1"},
      "x-tama-profile" => "tama-operations/2",
      "x-tama-source" => "exos",
      "paths" => Map.new(descriptors, &path/1)
    }
  end

  @doc """
  The document of what a target's providers offer, or nil without any. It holds only what
  a search looks at. The complete contracts stay with `ExOS.Providers`.
  """
  def reads(_, []), do: nil

  def reads(target, contracts) do
    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "Provider operations", "version" => "1"},
      "x-tama-profile" => "tama-operations/2",
      "x-tama-source" => "providers",
      "paths" => Map.new(contracts, &read(target, &1))
    }
  end

  @doc "The name under which a target's reads are indexed."
  def cassette(target), do: "reads_" <> digest(target)

  @doc """
  The private scope of a read, for `reads/2`. Providers of two targets can offer the same
  operation, so it names the target too.
  """
  def scope(target, contract), do: digest([target, 0, contract.operation_id])

  defp digest(value),
    do: :sha256 |> :crypto.hash(value) |> binary_part(0, 16) |> Base.encode16(case: :lower)

  defp read(target, contract) do
    fields =
      for {name, schema} <- Map.get(contract.input_schema, "properties", %{}), into: %{} do
        {name, if(is_map(schema), do: Map.take(schema, ["description"]), else: %{})}
      end

    operation = %{
      "operationId" => contract.operation_id,
      "summary" => contract.summary,
      "description" => contract.description,
      "x-tama-scopes" => [scope(target, contract)],
      "x-tama-destructive" => contract.effects != :read_only,
      "requestBody" => %{
        "required" => true,
        "content" => content(%{"type" => "object", "properties" => fields})
      },
      "responses" => %{
        "200" => %{"description" => "Result", "content" => content(%{"type" => "object"})}
      }
    }

    {"/operations/" <> contract.operation_id, %{"post" => operation}}
  end

  # The fields of a core descriptor, so that a gateway reads both in the same way.
  def public(%Contract{} = contract) do
    project? = Reads.project?(contract)

    contract
    |> Map.take(
      ~w(operation_id contract_version description permissions effects input_schema result_schema)a
    )
    |> Map.merge(%{
      governed: true,
      usage: call(contract) <> if(project?, do: project(), else: ""),
      resource_fields: if(project?, do: ["project"], else: []),
      approval: :none,
      idempotent: true,
      failure_codes: @failures,
      rollback: :not_applicable
    })
  end

  def public(descriptor), do: Map.put_new_lazy(descriptor, :usage, fn -> usage(descriptor) end)

  defp usage(d) do
    approval =
      if d.approval == :required, do: " Obtain approval for the exact input first.", else: ""

    call(d) <> approval
  end

  defp call(d) do
    "Call #{d.operation_id} with contract version #{d.contract_version} and an input object matching input_schema."
  end

  defp project do
    " It acts in one project. Without project in the input ExOS uses the only one you may read, or answers project_required and names them."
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
