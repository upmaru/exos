defmodule ExOS.Normals.PreviewTest do
  use ExOS.ProviderWriteCase

  alias ExOS.Capability.{Approval, Approvals, Budget, Governance}
  alias ExOS.{Executions, NormalFixtures, Normals, PolicyFixtures, Repo, UUIDv7}
  alias ExOS.Executions.{Pending, Submitted}
  alias ExOS.Journal.{Entry, Replay, Writer}
  alias ExOS.Normals.Capacity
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
        "principals" => ["agent:claude", "agent:other"],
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

    [approver] = PolicyFixtures.fields("baseline")["approvers"]
    fields = Map.put(fields, "approvers", [%{approver | "namespaces" => grant["namespaces"]}])
    baseline = PolicyFixtures.fields("baseline", Map.put(fields, "capacity", [room]))
    initial = if context[:uncapped], do: Map.delete(baseline, "capacity"), else: baseline
    owner = PolicyFixtures.fields("owner_grants", fields)

    without_disk = fn policy ->
      update_in(policy, ["grants", Access.at(0), "limits"], &Map.delete(&1, "disk_bytes"))
    end

    {initial, owner} =
      if context[:incomplete],
        do: {without_disk.(initial), without_disk.(owner)},
        else: {initial, owner}

    {:ok, :activated} = Store.activate(Jason.encode!(initial))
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

    {:ok,
     baseline: baseline,
     provider: provider,
     normal: active,
     location: key,
     write: write,
     descriptor: descriptor}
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

  describe "capacity on the submitted provider plan" do
    test "only the sealed question has the comparison, only admission reserves", ctx do
      script(ctx.provider, :usage, fn -> {200, @report} end)
      id = asks(ctx)
      assert_received {:usage, _}
      request = Repo.get!(Entry, Repo.get!(Approval, id).request_sequence)

      assert %{"comparison" => %{"asks_because" => ["automatic_off"]}} =
               request |> open_content() |> Jason.decode!()

      refute request.metadata =~ "reservation"
      assert entries("capability_intent") == []
      refute_received {:submitted, _, _}

      approve(ctx.key, id)
      reaches(id, "running", native())
      assert_received {:usage, _}
      refute_received {:usage, _}
      assert [%{"reservation" => limits}] = entries("capability_intent")
      assert limits == Map.put(effects()["limits"], "disk_bytes", @disk)
    end

    test "stopped instances take disk, and only the operator sees refusal amounts", ctx do
      full = put_in(@report, ["namespaces", "agents", "disk_bytes"], @disk * 4 + 1)
      script(ctx.provider, :usage, fn -> {200, full} end)
      response = json_response(submit(ctx.key, create()), 202)
      id = response["execution_id"]
      assert %{"stage" => "not_submitted", "reason" => "capacity_exceeded"} = response
      assert entries("approval_requested") == []
      assert entries("capability_intent") == []
      refute_received {:submitted, _, _}

      disk = %{
        "used" => @disk * 4 + 1,
        "reserved" => 0,
        "requested" => @disk,
        "limit" => @disk * 5,
        "left" => @disk - 1
      }

      private_refusal(ctx, id, %{"disk_bytes" => disk}, response)
    end

    test "overcommitted memory and disk each have zero left", ctx do
      limit = 8_589_934_592

      used = %{
        @report["namespaces"]["agents"]
        | "memory_bytes" => limit + 7,
          "memory_running_bytes" => limit + 7,
          "running" => 1,
          "disk_bytes" => @disk * 5 + 9
      }

      script(ctx.provider, :usage, fn ->
        {200, put_in(@report, ["namespaces", "agents"], used)}
      end)

      assert %{"reason" => "capacity_exceeded"} = json_response(submit(ctx.key, create()), 202)

      assert [
               %{
                 "capacity" => %{
                   "memory_bytes" => %{"left" => 0, "requested" => 1_073_741_824},
                   "disk_bytes" => %{"left" => 0, "requested" => @disk}
                 }
               }
             ] = entries("capability_denied")

      assert entries("approval_requested") == []
      refute_received {:submitted, _, _}
    end

    @tag namespaces: ["agents", "builds"]
    test "after a yes, running memory in another namespace takes the remaining room", ctx do
      left = 123_456_789
      stopped = put_in(@report["namespaces"]["agents"], ["memory_bytes"], 8_589_934_592 - left)
      report = put_in(@report, ["namespaces", "builds"], stopped)
      script(ctx.provider, :usage, fn -> {200, report} end)
      id = asks(ctx)
      running = %{stopped | "running" => 1, "memory_running_bytes" => stopped["memory_bytes"]}

      script(ctx.provider, :usage, fn ->
        {200, put_in(report, ["namespaces", "builds"], running)}
      end)

      approve(ctx.key, id)
      assert ended(id) == "not_submitted"

      memory = %{
        "used" => running["memory_running_bytes"],
        "reserved" => 0,
        "requested" => 1_073_741_824,
        "limit" => 8_589_934_592,
        "left" => left
      }

      private_refusal(ctx, id, %{"memory_bytes" => memory}, nil)
      assert entries("capability_intent") == []
      refute_received {:submitted, _, _}
    end

    test "a missing first read cannot make a create larger than the whole host ask", ctx do
      tighter =
        ctx.baseline
        |> Map.update!("revision", &(&1 + 1))
        |> put_in(["capacity", Access.at(0), "disk_bytes"], @disk - 1)

      {:ok, :activated} = Store.activate(Jason.encode!(tighter))
      script(ctx.provider, :usage, fn -> error(503, "busy") end)
      response = json_response(submit(ctx.key, create()), 202)
      assert %{"reason" => "capacity_exceeded", "execution_id" => id} = response
      disk = %{"requested" => @disk, "limit" => @disk - 1}
      private_refusal(ctx, id, %{"disk_bytes" => disk}, response)
      assert entries("approval_requested") == []
      refute_received {:submitted, _, _}
    end

    test "a missing second answer cannot spend the answer for the preview", ctx do
      script(ctx.provider, :usage, fn -> {200, @report} end)
      id = asks(ctx)
      script(ctx.provider, :usage, fn -> error(503, "busy") end)
      approve(ctx.key, id)
      assert ended(id) == "not_submitted"
      assert status(ctx.key, id)["reason"] == "provider_unavailable"
      assert entries("capability_intent") == []
      refute_received {:submitted, _, _}
    end

    test "the plan and first usage read share the dispatch timeout", ctx do
      {:ok, limits} = Budget.limits()
      parent = self()

      script(ctx.provider, :plan, fn answer ->
        send(parent, {:plan_at, System.os_time(:millisecond)})
        # Consume part of the budget in the scripted planner. Check the
        # outgoing protocol deadline, independent of how fast usage returns.
        ready = System.monotonic_time(:millisecond) + 100
        until(fn -> System.monotonic_time(:millisecond) >= ready end)
        answer
      end)

      script(ctx.provider, :usage, fn headers ->
        send(parent, {:until, String.to_integer(headers["exos-deadline"])})
        {200, @report}
      end)

      assert asks(ctx)
      assert_received {:plan_at, started}
      assert_received {:until, deadline}
      assert deadline <= started + limits.timeout_ms + 25
    end

    @tag namespaces: ["agents", "builds"]
    test "a partial report gives no comparison and never admits a create", ctx do
      script(ctx.provider, :usage, fn -> {200, @report} end)
      id = asks(ctx)
      request = Repo.get!(Entry, Repo.get!(Approval, id).request_sequence)
      refute Map.has_key?(Jason.decode!(open_content(request)), "comparison")
      approve(ctx.key, id)
      assert ended(id) == "not_submitted"
      assert status(ctx.key, id)["reason"] == "provider_unavailable"
      refute_received {:submitted, _, _}
    end

    test "admission checks age and binding again inside the writer", ctx do
      script(ctx.provider, :usage, fn -> {200, @report} end)
      id = asks(ctx)
      [{pid, _}] = Registry.lookup(Pending.Names, id)
      held = :sys.get_state(pid).resolved
      refute Map.has_key?(held, :sample)

      %{sample: {:admit, sequence, usage}} =
        Capacity.sample(held, :admit, Capacity.deadline(1_000))

      expired = %{usage | started_at: System.monotonic_time(:millisecond) - 10_000}
      other = put_in(usage.write.binding.guard, "other")
      {:ok, policy} = Store.current()

      positive = Map.put(held, :sample, {:admit, sequence, usage})

      assert {:ok, %{"reservation" => amounts}} =
               Writer.run(fn -> Capacity.check(policy, positive, :admit) end)

      assert amounts == held.request.limits

      stale = Map.put(held, :sample, {:preview, sequence, expired})

      assert {:error, %{"policy_reason" => "usage_unavailable"}} =
               Writer.run(fn -> Capacity.check(policy, stale, :preview) end)

      assert {:ok, %{}} =
               Writer.run(fn ->
                 Capacity.check(policy, Map.delete(stale, :comparison), :preview)
               end)

      for pair <- [{:preview, usage}, {:admit, expired}, {:admit, other}] do
        {stage, value} = pair
        resolved = Map.put(held, :sample, {stage, sequence, value})

        assert {:error, %{"policy_reason" => "usage_unavailable"}} =
                 Writer.run(fn -> Capacity.check(policy, resolved, :admit) end)
      end
    end

    test "a capacity reduction during the second read is binding", ctx do
      script(ctx.provider, :usage, fn -> {200, @report} end)
      id = asks(ctx)

      tighter =
        ctx.baseline
        |> Map.update!("revision", &(&1 + 1))
        |> put_in(["capacity", Access.at(0), "disk_bytes"], @disk)

      script(ctx.provider, :usage, fn ->
        {:ok, :activated} = Store.activate(Jason.encode!(tighter))
        {200, @report}
      end)

      approve(ctx.key, id)
      assert ended(id) == "not_submitted"
      assert status(ctx.key, id)["reason"] == "capacity_exceeded"
      assert entries("capability_intent") == []
    end

    @tag uncapped: true
    test "capacity first installed while waiting applies to the approved plan", ctx do
      id = asks(ctx)
      refute_received {:usage, _}
      more = Map.update!(ctx.baseline, "revision", &(&1 + 1))
      {:ok, :activated} = Store.activate(Jason.encode!(more))
      full = put_in(@report, ["namespaces", "agents", "disk_bytes"], @disk * 5)
      script(ctx.provider, :usage, fn -> {200, full} end)
      approve(ctx.key, id)
      assert ended(id) == "not_submitted"
      assert_received {:usage, _}
      assert status(ctx.key, id)["reason"] == "capacity_exceeded"
      refute_received {:submitted, _, _}
    end

    for state <- ["running", "indeterminate"] do
      @tag uncapped: true
      test "an uncapped create still #{state} counts when a capacity is installed", ctx do
        stop_follower()
        id = asks(ctx)
        approve(ctx.key, id)
        reaches(id, "running", native())
        refute_received {:usage, _}

        if unquote(state) == "indeterminate" do
          intent = Repo.get_by!(Entry, kind: "capability_intent")
          late = %{intent | recorded_at: System.os_time(:millisecond) - :timer.hours(30)}
          assert Submitted.record(late, :unknown, 0) == :ended
          reaches(id, "indeterminate", native())
        end

        {:ok, :activated} = Store.activate(Jason.encode!(next_revision(ctx.baseline)))
        full = put_in(@report, ["namespaces", "agents", "disk_bytes"], @disk * 3 + 1)
        script(ctx.provider, :usage, fn -> {200, full} end)
        assert %{"reason" => "capacity_exceeded"} = json_response(submit(ctx.key, create()), 202)

        assert [%{"capacity" => %{"disk_bytes" => %{"reserved" => @disk, "left" => left}}}] =
                 entries("capability_denied")

        assert left == @disk - 1

        script(ctx.provider, :usage, fn -> {200, @report} end)
        next = asks(ctx)
        approve(ctx.key, next)
        reaches(next, "running", native())
        assert ended(next) == "running"
      end
    end

    @tag uncapped: true, incomplete: true
    test "an unknown amount blocks admission and identifies the intent only to an operator",
         ctx do
      script(ctx.provider, :effects, effects())
      first = asks(ctx)
      approve(ctx.key, first)
      reaches(first, "running", native())
      refute_received {:usage, _}
      intent = Repo.get_by!(Entry, kind: "capability_intent")
      refute Map.has_key?(Jason.decode!(intent.metadata), "reservation")
      baseline = next_revision(ctx.baseline)

      owner =
        PolicyFixtures.fields("owner_grants", Map.take(baseline, ~w(grants revision approvers)))

      {:ok, :activated} = Store.activate(Jason.encode!(baseline))
      {:ok, :activated} = Store.activate_owner_grants(Jason.encode!(owner), "owner")
      script(ctx.provider, :effects, put_in(effects(), ["limits", "disk_bytes"], @disk))
      script(ctx.provider, :usage, fn -> {200, @report} end)
      result = json_response(submit(ctx.key, create()), 202)
      assert %{"stage" => "not_submitted", "reason" => "not_permitted"} = result
      denial = Repo.get_by!(Entry, kind: "capability_denied")
      refute Map.has_key?(Jason.decode!(denial.metadata), "capacity")
      path = "/journal?after=#{denial.sequence - 1}"
      owner = %{"principal" => "owner", "scopes" => ["journal.read"]}
      agent = %{"principal" => "agent:claude", "scopes" => ["executions.read", "journal.read"]}
      operator = json_response(signed(ctx.key, "GET", path, nil, owner), 200)

      assert Enum.any?(operator["entries"], fn e ->
               m = e["metadata"]

               m["policy_reason"] == "reservation_unknown" and
                 m["reservation_intent"] == intent.sequence and not Map.has_key?(m, "capacity")
             end)

      own = json_response(signed(ctx.key, "GET", path, nil, agent), 200)
      assert [%{"kind" => "execution_not_submitted"}] = own["entries"]
      refute Jason.encode!([result, own]) =~ "reservation"
      assert length(entries("capability_intent")) == 1
    end

    @tag namespaces: ["agents", "builds"]
    test "the current baseline determines which usage and reservations count", ctx do
      usage = put_in(@report, ["namespaces", "builds"], @report["namespaces"]["agents"])
      script(ctx.provider, :usage, fn -> {200, usage} end)

      script(
        ctx.provider,
        :effects,
        effects() |> Map.put("project", "builds") |> put_in(["limits", "disk_bytes"], @disk)
      )

      body = create(%{"project" => "builds", "name" => "other"})
      id = json_response(submit(ctx.key, body), 202)["execution_id"]
      approve(ctx.key, id)
      reaches(id, "running", native())

      script(ctx.provider, :effects, put_in(effects(), ["limits", "disk_bytes"], @disk))
      report = put_in(usage, ["namespaces", "agents", "disk_bytes"], @disk * 4)
      script(ctx.provider, :usage, fn -> {200, report} end)
      assert %{"reason" => "capacity_exceeded"} = json_response(submit(ctx.key, create()), 202)

      closed =
        ctx.baseline
        |> next_revision()
        |> put_in(["grants", Access.at(0), "namespaces"], ["agents"])

      {:ok, :activated} = Store.activate(Jason.encode!(closed))
      next = asks(ctx)
      approve(ctx.key, next)
      reaches(next, "running", native())
      assert ended(next) == "running"
    end

    test "a running create keeps its reservation through restart and replay", ctx do
      last = put_in(@report, ["namespaces", "agents", "disk_bytes"], @disk * 4)
      script(ctx.provider, :usage, fn -> {200, last} end)
      id = asks(ctx)
      approve(ctx.key, id)
      reaches(id, "running", native())
      stop_follower()
      restart()
      assert {:ok, _} = Replay.rebuild()
      assert %{"reason" => "capacity_exceeded"} = json_response(submit(ctx.key, create()), 202)

      assert [%{"capacity" => %{"disk_bytes" => %{"reserved" => @disk}}}] =
               entries("capability_denied")

      progress(ctx.provider, id, completed("failed"))
      start_follower(ctx.provider.root)
      reaches(id, "failed")
      assert asks(ctx)
    end

    for names <- [["agents"], ["agents", "builds"]] do
      @tag namespaces: names
      test "twenty approved requests compete for the last place in #{inspect(names)}", ctx do
        names = unquote(names)
        # On one namespace disk is binding. Across the two it is running memory.
        use = @report["namespaces"]["agents"]

        report =
          case names do
            [_] ->
              put_in(@report, ["namespaces", "agents", "disk_bytes"], @disk * 4)

            [_, other] ->
              memory = 7 * effects()["limits"]["memory_bytes"]

              busy = %{
                use
                | "running" => 1,
                  "memory_bytes" => memory,
                  "memory_running_bytes" => memory
              }

              put_in(@report, ["namespaces", other], busy)
          end

        compete(ctx, names, report)
      end
    end
  end

  # Hold every second read until all twenty writers are using the same view.
  # Two principals keep well inside the limit of 16 pending requests each.
  defp compete(ctx, names, report) do
    {:ok, original} = Budget.limits()
    saved = Application.fetch_env(:exos, Budget)

    on_exit(fn ->
      case saved do
        :error -> Application.delete_env(:exos, Budget)
        {:ok, value} -> Application.put_env(:exos, Budget, value)
      end
    end)

    Application.put_env(:exos, Budget, %{original | max_concurrent: 20, per_principal: 10})
    script(ctx.provider, :usage, fn -> {200, report} end)

    requests =
      for i <- 0..19 do
        principal = Enum.at(["agent:claude", "agent:other"], rem(i, 2))
        name = Enum.at(names, rem(i, length(names)))

        script(
          ctx.provider,
          :effects,
          effects() |> Map.put("project", name) |> put_in(["limits", "disk_bytes"], @disk)
        )

        body = create(%{"project" => name, "name" => "machine-#{i}"})
        response = json_response(submit(ctx.key, body, %{"principal" => principal}), 202)
        assert %{"stage" => "awaiting_approval", "execution_id" => id} = response
        id
      end

    assert entries("capability_intent") == []
    parent = self()

    script(ctx.provider, :usage, fn ->
      send(parent, {:counting, self()})

      receive do
        :report -> {200, report}
      after
        5_000 -> error(503, "busy")
      end
    end)

    for id <- requests, do: approve(ctx.key, id)

    readers =
      for _ <- requests do
        assert_receive {:counting, reader}, 5_000
        reader
      end

    for reader <- readers, do: send(reader, :report)
    assert Enum.frequencies_by(requests, &ended/1) == %{"running" => 1, "not_submitted" => 19}
    assert length(entries("capability_intent")) == 1

    assert Enum.frequencies_by(entries("execution_not_submitted"), & &1["reason"]) == %{
             "capacity_exceeded" => 19
           }

    assert_received {:submitted, _, _}
    refute_received {:submitted, _, _}
    assert {:ok, _} = Replay.verify()
  end

  defp private_refusal(ctx, id, expected, response) do
    denial = Repo.get_by!(Entry, kind: "capability_denied")

    assert Jason.decode!(denial.metadata)["capacity"] == expected

    owner = %{"principal" => "owner", "scopes" => ["journal.read"]}
    agent = %{"principal" => "agent:claude", "scopes" => ["executions.read", "journal.read"]}

    # Start immediately before the denial, even after many policy changes.
    path = "/journal?after=#{denial.sequence - 1}"

    journal = fn claims ->
      json_response(signed(ctx.key, "GET", path, nil, claims), 200)["entries"]
    end

    assert Enum.any?(journal.(owner), fn entry ->
             entry["sequence"] == denial.sequence and entry["metadata"]["correlation_id"] == id and
               entry["metadata"]["capacity"] == expected
           end)

    own = journal.(agent)

    assert [
             %{
               "kind" => "execution_not_submitted",
               "metadata" => %{"execution_id" => ^id, "reason" => "capacity_exceeded"} = outcome
             }
           ] = own

    refute Map.has_key?(outcome, "capacity")
    refute Enum.any?(own, &(&1["sequence"] == denial.sequence))
    host = {"macus", "agent:claude", host_id()}
    Application.put_env(:exos, Executions, %{host => %{read_own: true}})
    assert journal.(agent) == own
    events = feed(ctx.key, "agent:claude", ["executions.read"]) |> Enum.map(&elem(&1, 1))
    assert Enum.any?(events, &(&1["execution_id"] == id and &1["reason"] == "capacity_exceeded"))

    shown = status(ctx.key, id)
    assert shown["reason"] == "capacity_exceeded"
    visible = Jason.encode!([response, shown, own, events, entries("execution_not_submitted")])

    refute visible =~
             ~r/"(?:capacity|memory_bytes|disk_bytes|left|requested|reserved|used|limit)":/

    for %{"used" => used, "left" => left} <- Map.values(expected) do
      refute visible =~ ~r/\b#{used}\b/
      refute visible =~ ~r/\b#{left}\b/
    end
  end

  defp next_revision(document), do: Map.update!(document, "revision", &(&1 + 1))

  defp asks(ctx) do
    assert %{"stage" => "awaiting_approval", "execution_id" => id} =
             json_response(submit(ctx.key, create()), 202)

    id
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
