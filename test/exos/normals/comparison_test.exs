defmodule ExOS.Normals.ComparisonTest do
  use ExUnit.Case, async: true

  alias ExOS.{NormalFixtures, PolicyFixtures}
  alias ExOS.Normals.{Comparison, Document}

  @amounts ~w(cpu memory_bytes disk_bytes)
  @use %{
    "instances" => 3,
    "cpu" => 6,
    "memory_bytes" => 3_221_225_472,
    "disk_bytes" => 6_442_450_944,
    "running" => 1,
    "memory_running_bytes" => 1_073_741_824,
    "unlimited" => 0
  }
  @free %{"memory_bytes" => 2_147_483_648, "disk_bytes" => 4_294_967_296}
  @report %{"namespaces" => %{"agents" => @use}, "free" => @free}
  @room %{
    target: PolicyFixtures.target(),
    keep_free_memory_bytes: 1_073_741_824,
    keep_free_disk_bytes: 2_147_483_648
  }

  setup do
    limits = NormalFixtures.limits()

    plan =
      PolicyFixtures.plan(%{
        image: %{remote: "local", fingerprint: String.duplicate("a", 64)},
        networks: ["incusbr0"],
        limits: limits["instance"]["limits"]
      })

    normal = Document.new(Comparison.key(plan), 3, limits)

    preview = %{
      "config" => %{"limits.cpu" => "2", "limits.memory" => "1GiB"},
      "devices" => %{"root" => %{"type" => "disk"}, "eth0" => %{"type" => "nic"}},
      "omitted" => %{"config" => [], "devices" => %{}}
    }

    {:ok, plan: plan, normal: normal, preview: preview, report: @report, room: @room}
  end

  defp compare(ctx),
    do: Comparison.compare(ctx.plan, ctx.preview, ctx.normal, ctx.report, ctx.room)

  defp result(ctx) do
    assert {:ok, comparison} = compare(ctx)
    comparison
  end

  defp inside(ctx) do
    assert %{"inside" => true, "differs" => [], "asks_because" => ["automatic_off"]} = result(ctx)
  end

  test "at the limit and one less or more in every single and combined amount", ctx do
    inside(ctx)

    for path <- paths() do
      cap = get_in(ctx.normal, path)
      inside(update_in(ctx, [:normal | path], &(&1 + 1)))
      comparison = result(update_in(ctx, [:normal | path], &(&1 - 1)))
      assert comparison["asks_because"] == ["above_normal"]

      assert comparison["differs"] == [
               %{"field" => Enum.join(path, "."), "request" => cap, "normal" => cap - 1}
             ]

      assert comparison["suggested"] == NormalFixtures.limits()
      refute comparison["inside"]
    end
  end

  defp paths do
    Enum.map(@amounts, &["instance", "limits", &1]) ++
      Enum.map(["instances" | @amounts], &["namespace_total", &1])
  end

  test "each list can cover more but must cover every member, including the exact image pair",
       ctx do
    extras = %{
      "images" => %{"remote" => "other", "fingerprint" => String.duplicate("b", 64)},
      "instance_types" => "virtual-machine",
      "profiles" => "web",
      "networks" => "agents0",
      "config_keys" => "limits.disk",
      "device_types" => "usb"
    }

    for {field, extra} <- extras do
      path = [:normal, "instance", field]
      [first | rest] = requested = get_in(ctx, path)
      inside(put_in(ctx, path, [extra | requested]))
      comparison = result(put_in(ctx, path, rest))

      assert comparison["differs"] == [
               %{"field" => "instance." <> field, "normal" => rest, "request" => requested}
             ]

      assert comparison["suggested"]["instance"][field] == rest ++ [first]
    end

    [image] = ctx.normal["instance"]["images"]
    crossed = [Map.put(image, "remote", "other"), Map.put(extras["images"], "remote", "local")]
    result = result(put_in(ctx, [:normal, "instance", "images"], crossed))
    refute result["inside"]
    assert result["suggested"]["instance"]["images"] == crossed ++ [image]
  end

  test "a random change to a covered plan cannot pass when it exceeds a limit", ctx do
    for _ <- 1..300 do
      name = Enum.random(@amounts)
      allowed = ctx.plan.limits[name]
      delta = :rand.uniform(allowed)
      above = put_in(ctx.plan.limits[name], allowed + delta)
      comparison = result(above)
      assert "above_normal" in comparison["asks_because"]
      refute comparison["inside"]
      inside(put_in(ctx.plan.limits[name], delta))
    end
  end

  test "the first suggestion covers this plan and stopped instances too", ctx do
    comparison = result(%{ctx | normal: nil})
    assert comparison["asks_because"] == ["no_normal"]
    assert comparison["normal"] == nil
    assert comparison["use"] == Map.take(@use, ["instances" | @amounts])
    refute comparison["inside"]
    assert comparison["suggested"] == NormalFixtures.limits()
  end

  test "restricted settings, restricted devices, host paths and hidden values ask even inside",
       ctx do
    [key, other] = ctx.plan.config
    [disk, nic] = ctx.plan.devices

    for plan <- [
          %{ctx.plan | config: [%{key | restricted: true}, other]},
          %{ctx.plan | devices: [%{disk | restricted: true}, nic]},
          %{ctx.plan | devices: [%{disk | host_path: "/private"}, nic]}
        ] do
      assert %{"inside" => true, "asks_because" => ["restricted"], "suggested" => nil} =
               result(%{ctx | plan: plan})
    end

    device = put_in(ctx, [:preview, "omitted", "devices"], %{"eth0" => [], "root" => ["source"]})

    for hidden <- [hidden(ctx), device] do
      assert %{"inside" => true, "asks_because" => ["hidden_value"], "suggested" => nil} =
               result(hidden)
    end
  end

  defp hidden(ctx) do
    ctx
    |> update_in([:preview, "config"], &Map.delete(&1, "limits.cpu"))
    |> put_in([:preview, "omitted", "config"], ["limits.cpu"])
  end

  test "unknown free amounts, low memory and low disk are distinct from missing usage", ctx do
    for {field, reason} <- [{"memory_bytes", "low_memory"}, {"disk_bytes", "low_disk"}] do
      inside(update_in(ctx, [:report, "free", field], &(&1 + 1)))

      assert result(update_in(ctx, [:report, "free", field], &(&1 - 1)))["asks_because"] == [
               reason
             ]
    end

    assert result(put_in(ctx, [:report, "free"], nil))["asks_because"] == [
             "low_memory",
             "low_disk"
           ]
  end

  test "unbounded use cannot establish a total or suggest one", ctx do
    unlimited = put_in(ctx, [:report, "namespaces", "agents", "unlimited"], 1)

    assert %{"inside" => false, "asks_because" => ["unlimited_instance"], "suggested" => nil} =
             result(unlimited)
  end

  test "only bounded instances contribute, with positive CPU, memory and disk", ctx do
    minimum = %{
      @use
      | "cpu" => 3,
        "memory_bytes" => 3,
        "memory_running_bytes" => 1,
        "disk_bytes" => 3
    }

    inside(usage(ctx, minimum))

    for name <- @amounts, invalid <- [0, 2] do
      assert :unavailable = compare(usage(ctx, Map.put(minimum, name, invalid)))
    end

    none = %{
      minimum
      | "cpu" => 0,
        "memory_bytes" => 0,
        "memory_running_bytes" => 0,
        "disk_bytes" => 0
    }

    inside(usage(ctx, %{none | "instances" => 0, "running" => 0}))
    all_unlimited = %{none | "unlimited" => 3}
    assert result(usage(ctx, all_unlimited))["asks_because"] == ["unlimited_instance"]

    for name <- ["memory_running_bytes" | @amounts] do
      assert :unavailable = compare(usage(ctx, Map.put(all_unlimited, name, 1)))
    end
  end

  test "running and stopped memory have to account for every bounded instance", ctx do
    use = %{@use | "instances" => 5, "running" => 3, "unlimited" => 1, "memory_bytes" => 4}

    for bytes <- [2, 3] do
      valid = usage(ctx, %{use | "memory_running_bytes" => bytes})
      assert "unlimited_instance" in result(valid)["asks_because"]
    end

    for bytes <- [0, 1, 4, 5] do
      assert :unavailable = compare(usage(ctx, %{use | "memory_running_bytes" => bytes}))
    end

    # One bounded instance cannot contribute to both sums.
    assert :unavailable = compare(usage(ctx, %{@use | "unlimited" => 2}))
  end

  defp usage(ctx, counters), do: put_in(ctx, [:report, "namespaces", "agents"], counters)

  test "a suggestion cannot silently drop an existing member to fit", ctx do
    profiles = Enum.map(1..64, &"profile-#{&1}")
    full = put_in(ctx, [:normal, "instance", "profiles"], profiles)

    assert %{"inside" => false, "asks_because" => ["above_normal"], "suggested" => nil} =
             result(full)
  end

  test "a plan can differ in several fields and ask for several reasons at once", ctx do
    [first, second] = ctx.plan.config

    plan = %{
      ctx.plan
      | config: [%{first | restricted: true}, second],
        limits: Map.put(ctx.plan.limits, "cpu", 3)
    }

    changed =
      %{ctx | plan: plan}
      |> hidden()
      |> put_in([:report, "free"], nil)
      |> put_in([:report, "namespaces", "agents", "unlimited"], 1)

    comparison = result(changed)

    assert comparison["asks_because"] ==
             ~w(above_normal restricted hidden_value unlimited_instance low_memory low_disk)

    assert Enum.map(comparison["differs"], & &1["field"]) ==
             ~w(instance.limits.cpu namespace_total.cpu)

    refute comparison["inside"]
    refute comparison["suggested"]
  end

  test "no comparison on missing or malformed facts or another key", ctx do
    for changed <- [
          %{ctx | report: nil},
          %{ctx | room: %{}},
          put_in(ctx, [:normal, "principal"], "agent:other"),
          put_in(ctx, [:report, "namespaces"], %{}),
          put_in(ctx, [:report, "namespaces", "agents", "cpu"], -1),
          put_in(ctx, [:report, "namespaces", "agents", "running"], 4),
          put_in(ctx, [:report, "namespaces", "agents", "running"], 0),
          put_in(ctx, [:report, "namespaces", "agents", "running"], 3),
          put_in(ctx, [:report, "namespaces", "agents", "disk_bytes"], 9_007_199_254_740_991),
          put_in(ctx, [:report, "free"], %{}),
          put_in(ctx, [:preview, "config"], %{}),
          put_in(ctx, [:preview, "devices"], %{}),
          put_in(ctx, [:preview, "omitted", "devices"], %{"unknown" => []}),
          put_in(ctx, [:preview, "omitted", "devices"], %{"root" => "source"}),
          put_in(ctx, [:preview, "omitted", "devices"], %{"root" => [1]}),
          %{ctx | plan: %{ctx.plan | limits: Map.delete(ctx.plan.limits, "disk_bytes")}},
          %{ctx | plan: %{ctx.plan | limits: Map.put(ctx.plan.limits, "cpu", nil)}}
        ] do
      assert :unavailable = compare(changed)
    end
  end
end
