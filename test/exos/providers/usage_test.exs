defmodule ExOS.Providers.UsageTest do
  use ExOS.DataCase

  import ExOS.ScriptedProvider

  alias ExOS.Providers
  alias ExOS.Providers.{Usage, Writes}

  @empty %{
    "instances" => 0,
    "running" => 0,
    "unlimited" => 0,
    "cpu" => 0,
    "memory_bytes" => 0,
    "memory_running_bytes" => 0,
    "disk_bytes" => 0
  }
  @report %{
    "namespaces" => %{"agents" => @empty},
    "free" => %{"memory_bytes" => 1024, "disk_bytes" => 2048}
  }

  setup do
    provider = scripted()
    script(provider, :usage, fn -> {200, @report} end)
    {:ok, {_, write}} = Writes.resolve(host_id(), operation())
    {:ok, provider: provider, write: write}
  end

  test "asks once for the exact binding and operation, with no caller or input", ctx do
    names = for n <- 1..64, do: "namespace-#{n}"
    report = %{@report | "namespaces" => Map.new(names, &{&1, @empty})}
    script(ctx.provider, :usage, fn -> {200, report} end)
    assert {:ok, sample} = Usage.fetch(ctx.write, 1_000)
    assert_received {:usage, body}

    assert body == %{
             "provider" => "exos-incus",
             "target" => host_id(),
             "generation" => "7",
             "operation_id" => operation(),
             "contract_version" => "1"
           }

    assert {:ok, {ctx.write, report}} == Usage.for_write(sample, ctx.write, names)
    assert :unavailable == Usage.for_write(sample, ctx.write, ["closed" | names])
    refute inspect(sample) =~ "namespace-1"
    refute_received {:usage, _}
    refute_received {:planned, _}
    refute_received {:submitted, _, _}
  end

  test "a report expires at ten seconds and cannot come from the future", ctx do
    assert Usage.fresh?(-10_000, -10_000)
    assert Usage.fresh?(-10_000, -1)
    refute Usage.fresh?(-10_000, 0)
    refute Usage.fresh?(1, 0)
    assert {:ok, sample} = Usage.fetch(ctx.write, 1_000)
    now = System.monotonic_time(:millisecond)

    for start <- [now - 10_000, now + 60_000, nil] do
      assert :unavailable = Usage.for_write(%{sample | started_at: start}, ctx.write, ["agents"])
    end

    assert :unavailable = Usage.for_write(nil, ctx.write, ["agents"])
  end

  test "a restart with the same operation cannot inherit the old answer", ctx do
    assert {:ok, sample} = Usage.fetch(ctx.write, 1_000)
    assert_received {:usage, _}
    script(ctx.provider, :guard, "guard-2")
    until(fn -> match?([%{guard: "guard-2"}], Providers.bindings(host_id())) end)
    {:ok, {_, replacement}} = Writes.resolve(host_id(), operation())
    assert :unavailable = Usage.for_write(sample, ctx.write, ["agents"])
    assert :unavailable = Usage.for_write(sample, replacement, ["agents"])
    assert :unavailable = Usage.fetch(ctx.write, 1_000)
    refute_received {:usage, _}
    assert {:ok, _} = Usage.fetch(replacement, 1_000)
  end

  test "rejects incomplete, ambiguous or inconsistent totals anywhere in the report", ctx do
    duplicate = %Jason.OrderedObject{values: [{"cpu", 9} | Map.to_list(@empty)]}

    for report <- [
          Map.delete(@report, "free"),
          Map.put(@report, "timestamp", 1),
          put_in(@report, ["namespaces", "agents"], duplicate),
          put_in(@report, ["namespaces", "other"], %{"cpu" => 0}),
          put_in(@report, ["namespaces", "agents", "instances"], 1),
          put_in(@report, ["namespaces", "agents", "extra"], 1),
          put_in(@report, ["free", "disk_bytes"], -1),
          put_in(@report, ["free", "memory_bytes"], 1.5)
        ] do
      script(ctx.provider, :usage, fn -> {200, report} end)
      assert :unavailable = Usage.fetch(ctx.write, 1_000)
    end
  end

  test "the byte bound includes exactly 256 KiB", ctx do
    limit = 262_144
    remaining = limit - byte_size(Jason.encode!(sized(0)))
    at_limit = sized(remaining)
    too_large = sized(remaining + 1)
    assert byte_size(Jason.encode!(at_limit)) == limit
    assert byte_size(Jason.encode!(too_large)) == limit + 1
    script(ctx.provider, :usage, fn -> {200, at_limit} end)
    assert {:ok, _} = Usage.fetch(ctx.write, 3_000)
    script(ctx.provider, :usage, fn -> {200, too_large} end)
    assert :unavailable = Usage.fetch(ctx.write, 3_000)
  end

  defp sized(padding) do
    names =
      for n <- 1..1024, into: %{} do
        length = div(padding, 1024) + if(n <= rem(padding, 1024), do: 1, else: 0)
        {"n#{n}" <> String.duplicate("x", length), @empty}
      end

    %{@report | "namespaces" => names}
  end

  test "a refusal or absent provider gives no totals and is never retried", ctx do
    script(ctx.provider, :usage, fn -> {503, %{"error" => %{"kind" => "busy"}}} end)
    assert :unavailable = Usage.fetch(ctx.write, 1_000)
    assert_received {:usage, _}
    refute_received {:usage, _}
    stop_checking(ctx.provider.root)
    stop_supervised!(ctx.provider.server)
    assert :unavailable = Usage.fetch(ctx.write, 1_000)
  end
end
