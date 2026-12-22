defmodule ExOS.Inspection.LinuxTest do
  use ExOS.DataCase

  setup do: provision_reader()

  alias ExOS.Capability.{Registry, Schema}
  alias ExOS.{Catalog, Dispatcher}
  alias ExOS.Inspection.{Linux, Proc}

  @first %{
    cpu: {0, "cpu 100 10 20 500 10 1 2 0 60 2\ncpu0 33 3 4 250 8 1 1 0 20 0\n"},
    disk: {10, "8 0 sda 1 0 5 6 7 8 9 10 0 100 800\n8 1 sda1 1 0 5 6 7 8 9 10 0 80 700\n"},
    network:
      {20,
       """
       Inter-| Receive | Transmit
        face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed
         lo: 10 1 0 0 0 0 0 0 5 1 0 0 0 0 0 0
       eth0: 20 1 0 0 0 0 0 0 50 1 0 0 0 0 0 0
       eth1: 70 1 0 0 0 0 0 0 80 1 0 0 0 0 0 0
       """}
  }
  @last %{
    cpu: {300_000, "cpu 120 12 25 560 20 2 3 1 74 3\n"},
    disk: {500_010, "8 1 sda1 1 0 5 6 7 8 9 10 0 180 950\n8 0 sda 1 0 5 6 7 8 9 10 0 225 980\n"},
    network:
      {400_020,
       """
       Inter-| Receive | Transmit
        face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed
       eth1: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0
         lo: 110 1 0 0 0 0 0 0 205 1 0 0 0 0 0 0
       eth0: 70 1 0 0 0 0 0 0 150 1 0 0 0 0 0 0
       """},
    memory: {500_030, "MemTotal: 4096 kB\nMemFree: 512 kB\nMemAvailable: 1024 kB\n"},
    uptime: {500_040, "12345.07 76543.21\n"}
  }

  test "integer units, actual intervals and stable identities across reordered rows" do
    before = System.os_time(:millisecond)
    sample = Linux.sample(@first, @last)
    assert sample["sampled_at_ms"] in before..System.os_time(:millisecond)
    assert Schema.accepts?(Linux.descriptor().result_schema, sample)

    # 30 of 100 ticks busy. Guest times overlap user and nice.
    assert Map.delete(sample, "sampled_at_ms") == %{
             "cpu_available" => true,
             "cpu_busy_basis_points" => 3000,
             "cpu_interval_us" => 300_000,
             "disk_available" => true,
             "disk_peak_busy_basis_points" => 2500,
             "disk_interval_us" => 500_000,
             "network_available" => true,
             "network_interval_us" => 400_000,
             "network_rx_bytes_per_second" => 200,
             "network_tx_bytes_per_second" => 300,
             "memory_available" => true,
             "memory_total_bytes" => 4_194_304,
             "memory_available_bytes" => 1_048_576,
             "memory_used_bytes" => 3_145_728,
             "uptime_available" => true,
             "uptime_ms" => 12_345_070
           }
  end

  @tag :tmp_dir
  test "the reader accepts exactly 256 KiB and rejects a longer file with a valid prefix", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "diskstats")
    on_exit(fn -> File.rm(path) end)
    rows = elem(@last.disk, 1)
    complete = :binary.copy(" ", 256 * 1024 - byte_size(rows)) <> rows
    File.write!(path, complete)
    assert {time, ^complete} = Proc.read(:disk, dir)
    assert is_integer(time)

    assert %{"disk_peak_busy_basis_points" => 2500} =
             Proc.measure(:disk, @first.disk, {500_010, complete})

    File.write!(path, "\n", [:append])
    rejected = Proc.read(:disk, dir)
    assert rejected == :unavailable
    sample = Linux.sample(@first, %{@last | disk: rejected})
    refute sample["disk_available"]
    refute Map.has_key?(sample, "disk_peak_busy_basis_points")
    assert sample["network_rx_bytes_per_second"] == 200
    assert sample["memory_used_bytes"] == 3_145_728
  end

  @tag :tmp_dir
  test "a missing proc file fails independently of readable files", %{tmp_dir: dir} do
    path = Path.join(dir, "uptime")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "12345.07 76543.21\n")
    memory = Proc.read(:memory, dir)
    assert memory == :unavailable
    sample = Linux.sample(@first, %{@last | memory: memory, uptime: Proc.read(:uptime, dir)})
    refute sample["memory_available"]
    refute Map.has_key?(sample, "memory_used_bytes")
    assert sample["uptime_ms"] == 12_345_070
    assert sample["cpu_busy_basis_points"] == 3000
  end

  test "a missing source omits only that group's values" do
    for source <- Map.keys(@last) do
      sample = Linux.sample(@first, Map.put(@last, source, :unavailable))
      assert Schema.accepts?(Linux.descriptor().result_schema, sample)
      assert sample["#{source}_available"] == false
      expected = Linux.sample(@first, @last)

      for {name, value} <- expected, name != "sampled_at_ms" and name != "#{source}_available" do
        if String.starts_with?(name, "#{source}_") do
          refute Map.has_key?(sample, name)
        else
          assert sample[name] == value
        end
      end
    end
  end

  test "an idle counter measures zero, while missing baselines and no elapsed time are unavailable" do
    sample =
      Linux.sample(@first, %{@last | cpu: @first.cpu, disk: {1_000_010, elem(@first.disk, 1)}})

    refute sample["cpu_available"]
    assert sample["disk_peak_busy_basis_points"] == 0
    partial = Linux.sample(%{@first | network: :unavailable, disk: @last.disk}, @last)
    refute partial["network_available"]
    refute partial["disk_available"]
    assert partial["memory_available"]
  end

  test "counter regressions, hotplug and malformed values do not invent utilization" do
    changed = %{
      @last
      | cpu: {1_000, "cpu 99 12 25 560 20 2 3 1 74 3\n"},
        disk: {1_000, String.replace(elem(@last.disk, 1), "sda1", "sdb1")},
        network: {1_000, String.replace(elem(@last.network, 1), "eth0: 70", "eth0: 19")},
        memory: {1_000, "MemTotal: 1 kB\nMemAvailable: 2 kB\n"},
        uptime: {1_000, "not a time\n"}
    }

    sample = Linux.sample(@first, changed)
    assert map_size(sample) == 6
    for source <- Map.keys(@last), do: assert(sample["#{source}_available"] == false)
  end

  test "out-of-range integers and truncated rows cannot spoil independent sources" do
    sample =
      Linux.sample(@first, %{
        @last
        | memory: {1, "MemTotal: 9007199254740992 kB\nMemAvailable: 2 kB\n"},
          disk: {100, "8 0 sda 7 0 3\n"},
          network: {100, "Inter-| Receive | Transmit\n face |bytes\neth0: 1 2\n"}
      })

    refute sample["memory_available"]
    refute sample["disk_available"]
    refute sample["network_available"]
    assert sample["uptime_ms"] == 12_345_070
    assert sample["cpu_busy_basis_points"] == 3000
    assert Schema.accepts?(Linux.descriptor().result_schema, sample)
  end

  test "only an authorized caller can discover and dispatch the fixed host sample" do
    previous = Application.fetch_env(:exos, Dispatcher)

    on_exit(fn ->
      Registry.withdraw("system.sample")

      case previous do
        {:ok, env} -> Application.put_env(:exos, Dispatcher, env)
        :error -> Application.delete_env(:exos, Dispatcher)
      end
    end)

    :ok = Registry.register(Linux)
    caller = %{gateway: "local", principal: "alice", target: "pi", scopes: ["host.inspect"]}

    Application.put_env(:exos, Dispatcher, %{
      {"local", "alice", "pi", "system.sample", "1"} => caller.scopes
    })

    for denied <- [%{caller | scopes: ["workspace.read"]}, %{caller | principal: "bob"}] do
      assert {:error, :unavailable} = Dispatcher.describe(denied, "system.sample")

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(denied, "system.sample", "1", %{})
    end

    assert {:ok, descriptor} = Dispatcher.describe(caller, "system.sample")

    assert {:ok, %{results: [^descriptor]}} =
             Catalog.search(caller, %{"query" => "system.sample"})

    assert {:error, %{code: :invalid_input}} =
             Dispatcher.dispatch(caller, "system.sample", "1", %{"path" => "/tmp"})

    result = Dispatcher.dispatch(caller, "system.sample", "1", %{})

    if :os.type() == {:unix, :linux} do
      assert {:ok, %{result: sample}} = result
      assert Schema.accepts?(descriptor.result_schema, sample)
      assert is_integer(sample["uptime_ms"]) and sample["uptime_ms"] > 0
      assert sample["memory_available"]
      assert sample["cpu_available"]
      assert is_integer(sample["cpu_interval_us"]) and sample["cpu_interval_us"] > 0
    else
      assert {:error, %{code: :unavailable}} = result
    end
  end
end
