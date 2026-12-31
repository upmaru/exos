defmodule ExOS.Normals.PreviewTest do
  use ExOS.ProviderWriteCase

  alias ExOS.Capability.{Approval, Approvals, Budget, Governance}
  alias ExOS.Journal.Entry
  alias ExOS.{NormalFixtures, Normals, PolicyFixtures, Repo, UUIDv7}
  alias ExOS.Policy.Store
  alias ExOS.Providers
  alias ExOS.Providers.{Usage, Writes}

  @disk 2_147_483_648
  @report %{
    "namespaces" => %{
      "agents" => %{
        "instances" => 1,
        "running" => 0,
        "cpu" => 2,
        "memory_bytes" => 1024,
        "memory_running_bytes" => 0,
        "disk_bytes" => @disk,
        "unlimited" => 0
      }
    },
    "free" => %{"memory_bytes" => 8_589_934_592, "disk_bytes" => 10_737_418_240}
  }

  setup context do
    grant =
      PolicyFixtures.grant(%{
        "namespaces" => Map.get(context, :namespaces, ["agents"]),
        "image_remotes" => ["local"],
        "approval" => "always",
        "limits" => %{"cpu" => 4, "memory_bytes" => 8_589_934_592, "disk_bytes" => @disk}
      })

    room = %{
      "target" => host_id(),
      "memory_bytes" => 8_589_934_592,
      "disk_bytes" => 10_737_418_240,
      "keep_free_memory_bytes" => 1024,
      "keep_free_disk_bytes" => 1024
    }

    fields = %{
      "revision" => System.unique_integer([:positive, :monotonic]) + 2,
      "grants" => [grant]
    }

    baseline = PolicyFixtures.fields("baseline", Map.put(fields, "capacity", [room]))
    owner = PolicyFixtures.fields("owner_grants", fields)
    {:ok, :activated} = Store.activate(Jason.encode!(baseline))
    {:ok, :activated} = Store.activate_owner_grants(Jason.encode!(owner), "owner")

    key =
      NormalFixtures.key(%{
        "principal" => "agent:claude",
        "namespace" => "agents",
        "operation" => operation()
      })

    limits =
      NormalFixtures.limits()
      |> put_in(["instance", "networks"], ["agents0"])
      |> put_in(["instance", "images"], [effects()["image"]])

    {:ok, active} = NormalFixtures.set(key, 0, limits)

    provider = scripted()
    script(provider, :effects, put_in(effects(), ["limits", "disk_bytes"], @disk))
    {:ok, {descriptor, write}} = Writes.resolve(host_id(), operation())
    {:ok, provider: provider, normal: active, location: key, write: write, descriptor: descriptor}
  end

  test "only the sealed preview shows the comparison, and the held plan binds it", ctx do
    plan = preview(ctx, sample(ctx))
    assert plan.comparison["normal"] == %{"revision" => 1, "digest" => ctx.normal.digest}
    assert plan.comparison["asks_because"] == ["automatic_off"]

    approval = Repo.get!(Approval, plan.approval_id)
    entry = Repo.get!(Entry, approval.request_sequence)
    shown = entry |> open_content() |> Jason.decode!()
    assert shown["preview"] == plan.preview
    assert shown["comparison"] == plan.comparison
    refute Map.has_key?(shown, "plan")
    refute entry.metadata =~ "comparison"
    assert Jason.decode!(entry.metadata)["plan_sha256"] == approval.plan_sha256

    assert {:ok, _} = NormalFixtures.withdraw(ctx.location, 1)
    assert {:ok, _} = Approvals.held(plan, approval)
    assert Governance.reviewed(ctx.descriptor, plan).comparison == plan.comparison
    assert :error = Approvals.held(Map.delete(plan, :comparison), approval)
    assert :error = Approvals.held(put_in(plan, [:comparison, "inside"], false), approval)
    assert preview(ctx, sample(ctx)).comparison["asks_because"] == ["no_normal"]
  end

  test "reported low or unknown free space and unbounded use still ask", ctx do
    low = put_in(@report, ["free", "disk_bytes"], @disk)
    unlimited = put_in(@report, ["namespaces", "agents", "unlimited"], 1)
    unlimited = put_in(unlimited, ["namespaces", "agents", "instances"], 2)

    for {report, reasons} <- [
          {low, ["low_disk"]},
          {%{@report | "free" => nil}, ["low_memory", "low_disk"]},
          {unlimited, ["unlimited_instance"]}
        ] do
      plan = preview(ctx, sample(ctx, report))
      assert plan.comparison["asks_because"] == reasons
    end

    assert entries("capability_intent") == []
    refute_received {:submitted, _, _}
  end

  @tag namespaces: ["agents", "builds"]
  test "the report must cover all namespaces counted for this target", ctx do
    refute Map.has_key?(preview(ctx, sample(ctx)), :comparison)
    complete = put_in(@report, ["namespaces", "builds"], @report["namespaces"]["agents"])
    assert preview(ctx, sample(ctx, complete)).comparison["asks_because"] == ["automatic_off"]
  end

  test "a usage sample expires while the provider prepares the plan", ctx do
    sample = sample(ctx)
    # Age the sample so the plan crosses its deadline without a ten-second wait.
    started = System.monotonic_time(:millisecond) - 9_750
    sample = %{sample | started_at: started}
    assert {:ok, @report} = Usage.for_write(sample, ctx.write, ["agents"])

    script(ctx.provider, :plan, fn answer ->
      until(fn -> not Usage.fresh?(started, System.monotonic_time(:millisecond)) end)
      answer
    end)

    refute Map.has_key?(preview(ctx, sample), :comparison)
    assert_received {:planned, _}
    assert_received {:usage, _}
    refute_received {:usage, _}
  end

  test "a registration replaced while planning cannot supply the comparison", ctx do
    sample = sample(ctx)

    script(ctx.provider, :plan, fn answer ->
      script(ctx.provider, :guard, "guard-2")
      until(fn -> match?([%{guard: "guard-2"}], Providers.bindings(host_id())) end)
      answer
    end)

    refute Map.has_key?(preview(ctx, sample), :comparison)
    refute_received {:submitted, _, _}
  end

  test "a new guard in the plan invalidates usage before the registry catches up", ctx do
    sample = sample(ctx)

    script(ctx.provider, :plan, fn {status, body} ->
      {status, Map.put(body, "guard", "guard-2")}
    end)

    refute Map.has_key?(preview(ctx, sample), :comparison)
  end

  test "the sealed comparison marks only device options actually omitted", ctx do
    for {names, reason} <- [{[], "automatic_off"}, {["source"], "hidden_value"}] do
      script(ctx.provider, :plan, fn {status, body} ->
        {status, put_in(body, ["preview", "omitted", "devices"], %{"root" => names})}
      end)

      plan = preview(ctx, sample(ctx))
      approval = Repo.get!(Approval, plan.approval_id)
      entry = Repo.get!(Entry, approval.request_sequence)
      shown = entry |> open_content() |> Jason.decode!()
      assert shown["preview"]["omitted"]["devices"] == %{"root" => names}
      assert shown["comparison"]["asks_because"] == [reason]
      assert shown["comparison"] == plan.comparison
      assert {:ok, _} = Approvals.held(plan, approval)
    end
  end

  test "no comparison from provider preview, the wrong registration or incomplete usage", ctx do
    script(ctx.provider, :plan, fn {status, body} ->
      {status, put_in(body, ["preview", "comparison"], %{"inside" => true})}
    end)

    refute Map.has_key?(preview(ctx, nil), :comparison)
    sample = sample(ctx)
    other = put_in(sample.write.binding.guard, "another-registration")
    refute Map.has_key?(preview(ctx, other), :comparison)
    incomplete = %{"namespaces" => %{}}
    refute Map.has_key?(preview(ctx, %{sample | report: incomplete}), :comparison)
    understated = put_in(@report, ["namespaces", "agents", "disk_bytes"], 0)
    refute Map.has_key?(preview(ctx, %{sample | report: understated}), :comparison)
  end

  @tag timeout: 180_000
  test "one hundred larger approvals once leave the normal and comparison unchanged", ctx do
    memory = effects()["limits"]["memory_bytes"]

    larger = fn n ->
      effects()
      |> put_in(["limits", "disk_bytes"], @disk)
      |> put_in(["limits", "memory_bytes"], memory + n)
    end

    script(ctx.provider, :effects, larger.(1))
    before = preview(ctx, sample(ctx)).comparison
    assert before["asks_because"] == ["above_normal"]
    script(ctx.provider, :submit, &{200, %{"receipt" => Map.merge(&1, completed())}})

    for n <- 1..100 do
      script(ctx.provider, :effects, larger.(n))
      id = json_response(submit(ctx.key, create()), 202)["execution_id"]
      approve(ctx.key, id)
      assert ended(id) == "succeeded"
    end

    assert length(entries("approval_decided")) == 100
    assert Normals.active(ctx.location) == ctx.normal
    script(ctx.provider, :effects, larger.(1))
    assert preview(ctx, sample(ctx)).comparison == before
  end

  defp sample(ctx, report \\ @report) do
    script(ctx.provider, :usage, fn -> {200, report} end)
    {:ok, sample} = Usage.fetch(ctx.write, 1_000)
    sample
  end

  defp preview(ctx, usage) do
    caller = %{
      gateway: "macus",
      target: host_id(),
      principal: "agent:claude",
      scopes: ["incus.write"]
    }

    input = %{"project" => "agents", "name" => "web"}
    context = Map.put(caller, :correlation_id, UUIDv7.generate())

    Budget.reserve(context, fn lease, limits ->
      {:ok, resolved} =
        Governance.prepare(
          caller,
          context,
          ctx.descriptor,
          ctx.write,
          input,
          {lease, limits},
          usage
        )

      {:ok, plan} = Approvals.request(context, ctx.descriptor, ctx.write, input, limits, resolved)
      plan
    end)
  end
end
