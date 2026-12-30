defmodule ExOS.Incus.Contracts do
  @moduledoc """
  The operations that this provider has, as one Tama operations document.

  The schemas and texts are those of `opsmaru_incus`, except that a read of an instance
  names in `omitted` what it leaves out, and has no ETag. Only the operations listed here
  are taken from it. A change of a schema needs a new contract version.

  Each acts in one project of Incus, so the input `project` is its namespace.
  """
  alias ExOS.Incus.{Instances, Values}
  alias Opsmaru.Incus.Operations.Composite

  @versions %{
    "incus_instance_create" => "1",
    "incus_instance_get" => "1",
    "incus_instance_list" => "1",
    "incus_instance_state_get" => "1"
  }

  @names %{"type" => "array", "items" => %{"type" => "string"}}
  @devices %{"type" => "object", "additionalProperties" => @names}

  @instance %{
    "type" => "object",
    "description" => "Native Instance record without the values that `omitted` names.",
    "required" => ["omitted"],
    "properties" => %{
      "omitted" => %{
        "type" => "object",
        "description" => "Names of what was left out. `fields` are fields of the instance.",
        "additionalProperties" => false,
        "properties" => %{
          "config" => @names,
          "expanded_config" => @names,
          "devices" => @devices,
          "expanded_devices" => @devices,
          "fields" => @names
        }
      }
    }
  }

  @doc "The document from which the cassette, the manifest and the checks are made."
  @spec document() :: map()
  def document do
    all = Composite.openapi()

    paths =
      for {name, version} <- @versions, into: %{} do
        path = "/operations/" <> name
        %{"post" => operation} = all["paths"][path]

        operation =
          Map.merge(operation, %{
            "x-exos-contract-version" => version,
            "x-exos-namespace" => "project"
          })

        {path, %{"post" => contract(name, operation)}}
      end

    %{all | "paths" => paths}
  end

  defp contract("incus_instance_create", operation), do: operation

  defp contract("incus_instance_list", operation) do
    operation
    |> read()
    |> put_in(result(["properties", "items", "items"]), @instance)
    |> Map.put(
      "description",
      "List the instances (containers and VMs) of one project in native order, up to `limit` " <>
        "or as many as fit into 256 KiB. `count` is the native total. " <> omitted()
    )
  end

  defp contract("incus_instance_get", operation) do
    operation
    |> read()
    |> put_in(result([]), %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["item"],
      "properties" => %{"item" => @instance}
    })
    |> Map.put(
      "description",
      "Read an instance's native record, without its ETag. " <> omitted()
    )
  end

  defp contract("incus_instance_state_get", operation), do: read(operation)

  defp read(operation) do
    operation
    |> Map.put("x-exos-effects", "read_only")
    |> put_in(["x-tama-bounds", "max_output_bytes"], Instances.max_bytes())
  end

  defp omitted do
    {config, device} = Values.shown()

    "Configuration values are returned only for keys that begin with " <>
      "#{Enum.join(config, ", ")}, and in devices only for #{Enum.join(device, ", ")}. " <>
      "`omitted` names everything else, because it may hold secrets."
  end

  defp result(path), do: ["responses", "200", "content", "application/json", "schema"] ++ path
end
