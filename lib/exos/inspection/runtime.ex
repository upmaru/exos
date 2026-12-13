defmodule ExOS.Inspection.Runtime do
  @moduledoc false

  # Long-lived ExOS registrations. The migrator exits after startup.
  # Never walk process lists, inspect mailboxes or call into a busy worker.
  @components [
    ExOS.Repo,
    ExOS.PubSub,
    ExOS.Gateway.Keys,
    ExOS.Journal.Writer,
    ExOS.Capability.Runtime,
    ExOS.DispatchWorkers,
    ExOS.Capability.Budget,
    ExOS.Capability.Registry,
    ExOS.Catalog,
    ExOS.Web.Endpoint
  ]

  def sample(alive? \\ &alive?/1, read_memory \\ &:erlang.memory/1) do
    service(alive?)
    |> Map.merge(beam())
    |> Map.merge(memory(read_memory))
  end

  defp alive?(name) do
    pid = Process.whereis(name)
    is_pid(pid) and Process.alive?(pid)
  end

  defp service(alive?) do
    if alive?.(ExOS.Supervisor) do
      live = Enum.count(@components, alive?)
      expected = length(@components)

      %{
        "service_available" => true,
        "service_state" => if(live == expected, do: "running", else: "degraded"),
        "service_live_components" => live,
        "service_expected_components" => expected
      }
    else
      %{"service_available" => false}
    end
  end

  defp beam do
    elapsed = System.monotonic_time() - :erlang.system_info(:start_time)

    %{
      "beam_process_count" => :erlang.system_info(:process_count),
      "beam_process_limit" => :erlang.system_info(:process_limit),
      "beam_schedulers_online" => :erlang.system_info(:schedulers_online),
      "beam_uptime_ms" => System.convert_time_unit(elapsed, :native, :millisecond)
    }
  end

  # Some allocator configurations do not support memory accounting.
  defp memory(read) do
    case read.(:total) do
      bytes when bytes in 0..9_007_199_254_740_991 ->
        %{"beam_memory_available" => true, "beam_memory_bytes" => bytes}

      _ ->
        %{"beam_memory_available" => false}
    end
  catch
    :error, :notsup -> %{"beam_memory_available" => false}
  end
end
