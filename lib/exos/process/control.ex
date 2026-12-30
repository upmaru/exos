defmodule ExOS.Process.Control do
  @moduledoc """
  Opt-in capabilities for the caller's own active launches. Each operation
  needs a separate grant on the exact workspace and executable digest.
  """

  alias ExOS.Process.{Control, Session}

  @handle %{"type" => "string", "maxLength" => 36}
  @resources %{
    "workspace" => %{"type" => "string", "maxLength" => 128},
    "sha256" => %{"type" => "string", "maxLength" => 64}
  }
  @number %{"type" => "integer"}
  @operations [
    {ExOS.Process.List, :list, "List your active process handles for one workspace and binary.",
     %{
       "handles" => %{"type" => "array", "maxItems" => 32, "items" => @handle},
       "truncated" => %{"type" => "boolean"}
     }},
    {ExOS.Process.Inspect, :inspect,
     "Sample elapsed time, CPU time and resident memory for one managed process.",
     %{
       "handle" => @handle,
       "elapsed_ms" => @number,
       "cpu_us" => @number,
       "resident_bytes" => @number
     }},
    {ExOS.Process.Terminate, :terminate,
     "Stop one managed process and reap its descendants after single-use approval.",
     %{"handle" => @handle, "terminated" => %{"type" => "boolean"}}}
  ]

  def modules, do: Enum.map(@operations, &elem(&1, 0))

  for {module, action, description, result} <- @operations do
    defmodule module do
      @moduledoc false
      @behaviour ExOS.Capability
      @action action
      @description description
      @result result

      @impl true
      def descriptor, do: Control.descriptor(@action, @description, @result)

      @impl true
      def execute(context, input), do: Session.request(@action, context, input)
    end
  end

  @doc false
  def descriptor(action, description, result) do
    read? = action != :terminate
    id = "process.#{action}"
    fields = if action == :list, do: @resources, else: Map.put(@resources, "handle", @handle)

    %{
      operation_id: id,
      contract_version: "1",
      description: description,
      usage:
        "Supply the granted workspace and SHA-256. Use only handles from process.list for this identity and target. Handles expire at process exit.",
      input_schema: schema(fields),
      result_schema: schema(result),
      resource_fields: ["workspace", "sha256"],
      namespace_field: nil,
      permissions: [id],
      effects: if(read?, do: :read_only, else: :destructive),
      idempotent: read?,
      failure_codes: [:not_found, :unavailable, :failed],
      approval: if(read?, do: :none, else: :required),
      rollback: if(read?, do: :not_applicable, else: :unsupported)
    }
  end

  defp schema(fields) do
    %{
      "type" => "object",
      "properties" => fields,
      "required" => Enum.sort(Map.keys(fields)),
      "additionalProperties" => false
    }
  end
end
