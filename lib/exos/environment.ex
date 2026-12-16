defmodule ExOS.Environment do
  @moduledoc """
  Operator-provisioned environments keyed first by the authenticated host,
  then by an environment ID. Only the two discovery reads expose this inventory.
  """
  alias ExOS.Capability
  alias ExOS.Capability.{Policy, Registry}
  alias ExOS.Environment.Describe

  @doc false
  def inventory(target) do
    with %{^target => entries} when is_map(entries) and map_size(entries) <= 32 <-
           Application.get_env(:exos, __MODULE__, %{}),
         true <- Enum.all?(entries, &valid?/1) do
      {:ok, entries}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp valid?(
         {id, %{os: os, architecture: arch, kind: kind, ready: ready, operations: ops} = entry}
       )
       when map_size(entry) == 5 and os in ["macos", "linux"] and arch in ["arm64", "x86_64"] and
              kind in ["host", "guest"] and is_boolean(ready) do
    Policy.identifier?(id) and valid_operations?(os, ops)
  end

  defp valid?(_), do: false

  defp valid_operations?(os, ops) when map_size(ops) <= 32 do
    Enum.all?(ops, fn {op, version} ->
      Capability.operation_id?(op) and supported?(os, op) and
        is_binary(version) and byte_size(version) in 1..128 and
        Regex.match?(~r/\A[A-Za-z0-9._:-]+\z/, version)
    end)
  end

  defp valid_operations?(_, _), do: false

  defp supported?("macos", op), do: op in ["application.launch", "application.status"]
  defp supported?("linux", "process." <> _), do: true
  defp supported?(_, _), do: false

  @doc false
  def visible_ids(caller, entries) do
    case Registry.resolve_for(caller, "environment.describe") do
      {:ok, %{contract_version: "1"}, Describe, bindings} ->
        bindings
        |> Enum.map(& &1["environment"])
        |> Enum.filter(&Map.has_key?(entries, &1))
        |> Enum.uniq()
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc false
  def operations(caller, id, configured) do
    for {op, version} <- configured,
        {:ok, %{contract_version: ^version}, _, bindings} <- [Registry.resolve_for(caller, op)],
        Enum.any?(bindings, &match?(%{"environment" => ^id}, &1)) do
      op
    end
    |> Enum.sort()
  end

  @doc false
  def object(fields) do
    %{
      "type" => "object",
      "properties" => fields,
      "required" => Map.keys(fields),
      "additionalProperties" => false
    }
  end

  @doc false
  def identifiers do
    %{"type" => "array", "maxItems" => 32, "items" => %{"type" => "string", "maxLength" => 128}}
  end
end
