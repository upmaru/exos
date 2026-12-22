defmodule ExOS.Inspection.HostTest do
  use ExOS.DataCase

  setup do: provision_reader()

  alias ExOS.Capability.{Registry, Schema}
  alias ExOS.{Catalog, Dispatcher}
  alias ExOS.Inspection.{Host, Linux, Runtime}

  @caller %{gateway: "local", principal: "operator", target: "pi", scopes: ["host.inspect"]}
  @workspace %{@caller | principal: "agent", scopes: ["workspace.read"]}

  test "the combined contract preserves the original Linux result and reports the current VM" do
    linux = Linux.sample(%{}, %{uptime: {1, "12345.07 76543.21\n"}})
    start = uptime()
    sample = Host.complete(linux)
    assert sample["beam_uptime_ms"] in start..uptime()
    assert sample["beam_schedulers_online"] == :erlang.system_info(:schedulers_online)
    assert sample["beam_process_limit"] == :erlang.system_info(:process_limit)
    assert sample["beam_process_count"] in 1..sample["beam_process_limit"]
    assert sample["beam_memory_available"]
    assert is_integer(sample["beam_memory_bytes"]) and sample["beam_memory_bytes"] > 0

    assert sample["service_state"] == "running"
    assert sample["service_live_components"] == sample["service_expected_components"]
    assert sample["service_live_components"] > 0
    assert sample["uptime_ms"] == 12_345_070
    refute sample["cpu_available"]
    assert Schema.accepts?(Host.descriptor().result_schema, sample)
    refute Schema.accepts?(Linux.descriptor().result_schema, sample)
    assert Schema.accepts?(Linux.descriptor().result_schema, linux)
  end

  test "missing components degrade service health without disclosing process identities" do
    sample = Runtime.sample(&(&1 != ExOS.Catalog))
    assert sample["service_available"]
    assert sample["service_state"] == "degraded"
    assert sample["service_live_components"] + 1 == sample["service_expected_components"]
    refute Jason.encode!(sample) =~ "Catalog"
  end

  test "a missing supervisor and unsupported memory leave independent counters available" do
    sample = Runtime.sample(fn _ -> false end, fn :total -> :erlang.error(:notsup) end)
    refute sample["service_available"]
    refute sample["beam_memory_available"]
    refute Map.has_key?(sample, "service_state")
    refute Map.has_key?(sample, "service_live_components")
    refute Map.has_key?(sample, "beam_memory_bytes")
    assert sample["beam_process_limit"] == :erlang.system_info(:process_limit)

    assert Schema.accepts?(
             Host.descriptor().result_schema,
             Map.merge(Linux.sample(%{}, %{}), sample)
           )
  end

  test "the host must opt in to version 2 for both discovery and dispatch" do
    previous = Application.fetch_env(:exos, Dispatcher)

    on_exit(fn ->
      Registry.withdraw("system.sample")

      case previous do
        {:ok, value} -> Application.put_env(:exos, Dispatcher, value)
        :error -> Application.delete_env(:exos, Dispatcher)
      end
    end)

    :ok = Registry.register(Host)
    grant("1")
    assert_hidden(@caller)

    grant("2")
    assert_hidden(@workspace)
    assert_hidden(%{@caller | scopes: @workspace.scopes})
    assert_hidden(%{@workspace | scopes: @caller.scopes})

    assert {:ok, %{results: [descriptor]}} =
             Catalog.search(@caller, %{"query" => "system.sample"})

    assert descriptor == Host.descriptor()
    assert descriptor.contract_version == "2"

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(@caller, "system.sample", "1", %{})

    assert {:error, %{code: :invalid_input}} =
             Dispatcher.dispatch(@caller, "system.sample", "2", %{"service" => "other"})

    result = Dispatcher.dispatch(@caller, "system.sample", "2", %{})

    if :os.type() == {:unix, :linux} do
      assert {:ok, %{result: sample}} = result
      assert Schema.accepts?(descriptor.result_schema, sample)
      assert sample["service_state"] == "running"
      assert sample["beam_schedulers_online"] == :erlang.system_info(:schedulers_online)
      assert sample["uptime_available"]
    else
      assert {:error, %{code: :unavailable}} = result
    end
  end

  defp grant(version) do
    Application.put_env(:exos, Dispatcher, %{
      {"local", "operator", "pi", "system.sample", version} => @caller.scopes
    })
  end

  defp assert_hidden(caller) do
    assert {:ok, %{results: []}} = Catalog.search(caller, %{"query" => "system.sample"})

    assert {:error, %{code: :unavailable} = error} =
             Dispatcher.dispatch(caller, "system.sample", "2", %{})

    assert Map.keys(error) |> Enum.sort() == [:code, :correlation_id]
  end

  defp uptime do
    System.convert_time_unit(
      System.monotonic_time() - :erlang.system_info(:start_time),
      :native,
      :millisecond
    )
  end
end
