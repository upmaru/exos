defmodule ExOS.Inspection.Linux do
  @moduledoc """
  On-demand, read-only Linux inspection. Register from trusted host code.
  Each source has an availability flag. Only measured values appear in the
  response, so an unavailable counter cannot be mistaken for a zero.
  """
  @behaviour ExOS.Capability

  alias ExOS.Inspection.Proc

  @counters [:cpu, :disk, :network]
  @sources @counters ++ [:memory, :uptime]
  @interval_ms 250
  @flags Enum.map(@sources, &"#{&1}_available")
  @measurements ~w(cpu_busy_basis_points cpu_interval_us
                   disk_peak_busy_basis_points disk_interval_us
                   network_rx_bytes_per_second network_tx_bytes_per_second network_interval_us
                   memory_total_bytes memory_available_bytes memory_used_bytes uptime_ms)

  @impl true
  def descriptor do
    flags = Map.new(@flags, &{&1, %{"type" => "boolean"}})
    values = Map.new(["sampled_at_ms" | @measurements], &{&1, %{"type" => "integer"}})

    %{
      operation_id: "system.sample",
      contract_version: "1",
      description: "Sample Linux CPU, memory, disk I/O, network traffic and uptime.",
      usage: """
      Pass an empty object. Each available source returns integer measurements.
      Busy values use basis points (10000 = 100%). Disk reports the busiest block
      device or partition. Network sums non-loopback traffic. Counter intervals
      are measured in microseconds. sampled_at_ms is Unix time at completion.
      A false availability flag means the source's measurements are omitted.
      """,
      input_schema: schema(%{}, []),
      result_schema: schema(Map.merge(flags, values), ["sampled_at_ms" | @flags]),
      permissions: ["host.inspect"],
      resource_fields: [],
      namespace_field: nil,
      effects: :read_only,
      idempotent: true,
      failure_codes: [:unavailable],
      approval: :none,
      rollback: :not_applicable
    }
  end

  defp schema(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  @impl true
  def execute(_context, _input) do
    case :os.type() do
      {:unix, :linux} ->
        first = Map.new(@counters, &{&1, Proc.read(&1)})
        Process.sleep(@interval_ms)
        last = Map.new(@sources, &{&1, Proc.read(&1)})
        {:ok, sample(first, last)}

      _ ->
        {:error, :unavailable}
    end
  end

  @doc false
  def sample(first, last) do
    sample = %{"sampled_at_ms" => System.os_time(:millisecond)}

    Enum.reduce(@sources, sample, fn source, result ->
      flag = "#{source}_available"

      case Proc.measure(source, first[source], last[source]) do
        :unavailable -> Map.put(result, flag, false)
        fields -> result |> Map.put(flag, true) |> Map.merge(fields)
      end
    end)
  end
end
