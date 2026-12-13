defmodule ExOS.Inspection.Host do
  @moduledoc """
  Version 2 of system.sample includes the ExOS service and the local BEAM.
  Hosts opt into this result contract by registering Host in place of Linux
  and explicitly granting the new version.
  """
  @behaviour ExOS.Capability

  alias ExOS.Inspection.{Linux, Runtime}

  @beam ~w(beam_process_count beam_process_limit beam_schedulers_online beam_uptime_ms)
  @optional ~w(service_live_components service_expected_components beam_memory_bytes)

  @impl true
  def descriptor do
    linux = Linux.descriptor()

    %{
      linux
      | contract_version: "2",
        description:
          "Sample Linux CPU, memory, disk I/O, network, uptime, ExOS service health and BEAM metrics.",
        usage: """
        Pass an empty object. Busy values use basis points (10000 = 100%).
        Disk reports the busiest block device or partition. Network sums
        non-loopback bytes per second. Counter intervals are in microseconds.
        service_state reports running or degraded based on live ExOS components.
        BEAM fields report process count and limit, online schedulers, VM uptime
        in milliseconds and allocated memory in bytes when supported.
        False availability flags indicate omitted fields. sampled_at_ms is
        Unix time in milliseconds at the end of collection.
        """,
        result_schema: result_schema(linux.result_schema)
    }
  end

  defp result_schema(schema) do
    runtime =
      (@beam ++ @optional)
      |> Map.new(&{&1, %{"type" => "integer"}})
      |> Map.put("service_available", %{"type" => "boolean"})
      |> Map.put("service_state", %{"type" => "string", "maxLength" => 8})
      |> Map.put("beam_memory_available", %{"type" => "boolean"})

    %{
      schema
      | "properties" => Map.merge(schema["properties"], runtime),
        "required" => schema["required"] ++ @beam ++ ~w(service_available beam_memory_available)
    }
  end

  @impl true
  def execute(context, input) do
    with {:ok, linux} <- Linux.execute(context, input) do
      {:ok, complete(linux)}
    end
  end

  @doc false
  def complete(linux) do
    linux
    |> Map.merge(Runtime.sample())
    |> Map.put("sampled_at_ms", System.os_time(:millisecond))
  end
end
