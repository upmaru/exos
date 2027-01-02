defmodule ExOS.Web.IncusCreateTest do
  @moduledoc """
  A governed create from the gateway to a scripted Incus, through the packaged provider and
  the provider kit. The tests count the creates that arrive at Incus: at most one for each write.

  They need the compiled provider, so `mix test` leaves them out. Run them with
  `mise run check:create`.
  """
  use ExOS.ProviderWriteCase
  @moduletag :incus_provider
  @moduletag timeout: 120_000

  alias ExOS.Capability.Approval
  alias ExOS.Executions.{Execution, Pending}
  alias ExOS.{IncusStand, Repo}
  alias ExOS.Journal.{Entry, Replay}

  # The size that the profile on the scripted Incus gives the root disk.
  @disk 10_737_418_240
  @gib 1_073_741_824
  @limits %{"cpu" => 4, "memory_bytes" => 8_589_934_592, "disk_bytes" => @disk}

  @input %{
    "project" => "agents",
    "name" => "web",
    "image" => %{"alias" => "web"},
    "config" => %{"limits.cpu" => "2"},
    "start" => true
  }

  setup do
    allow()
    stand = IncusStand.start(host_id())
    enable(stand.root)
    {:ok, stand: stand}
  end

  # The provider states the size of the disk, so every grant needs a limit for it.
  defp allow(changes \\ %{}, documents \\ %{}),
    do: grant(Map.merge(%{"limits" => @limits}, changes), documents)

  defp waits(key, input \\ @input) do
    receipt = json_response(submit(key, create(input)), 202)
    assert %{"stage" => "awaiting_approval", "execution_id" => id} = receipt
    id
  end

  # The end of a write. No entry of the journal is there twice, and it can be replayed.
  defp ends(key, id, stage, reason \\ nil) do
    until(fn -> Repo.get!(Execution, id).current_state == stage end, 1_500)
    assert status(key, id)["reason"] == reason
    kinds = for {kind, _} <- journal(id), do: kind
    assert kinds == Enum.uniq(kinds)
    assert {:ok, _} = Replay.verify()
  end

  # Until its create is at Incus, which does not answer yet.
  defp creating(stand, key) do
    :ok = IncusStand.answer(stand, :hold)
    id = waits(key)
    approve(key, id)
    until(fn -> IncusStand.creates(stand) == 1 end)
    id
  end

  # Holds a write between its approval and its admission.
  defp approved(key, id) do
    :ok = :sys.suspend(ExOS.Capability.Budget)
    approve(key, id)
  end

  defp go_on(id) do
    :ok = :sys.resume(ExOS.Capability.Budget)
    ended(id)
  end

  for {status, stage} <- [{200, "succeeded"}, {400, "failed"}] do
    test "one approved create is sent once and ends as #{stage}", %{key: key, stand: stand} do
      id = waits(key)
      assert IncusStand.creates(stand) == 0
      approve(key, id)
      reaches(id, "running", native())
      :ok = IncusStand.finish(stand, unquote(status))
      ends(key, id, unquote(stage))
      assert status(key, id)["native_operation_id"] == native()
      assert IncusStand.creates(stand) == 1
    end
  end

  describe "ExOS stops" do
    test "while the write waits: it never starts", %{key: key, stand: stand} do
      id = waits(key)
      restart()
      ends(key, id, "not_submitted", "restarted")
      assert IncusStand.creates(stand) == 0
    end

    test "after the approval and before the admission: it never starts", ctx do
      id = waits(ctx.key)
      approved(ctx.key, id)
      restart()
      ends(ctx.key, id, "not_submitted", "restarted")
      assert IncusStand.creates(ctx.stand) == 0
    end

    test "after the admission and before the submission: nothing is sent later", ctx do
      %{key: key, stand: stand} = ctx
      submit_within(1_500)
      stop_follower()
      id = waits(key)
      approved(key, id)
      # The last check before the submission asks this process, which stops answering as
      # soon as the intent is in the journal.
      after_intent(fn -> :sys.suspend(ExOS.Providers) end)
      :ok = :sys.resume(ExOS.Capability.Budget)
      until(fn -> checks_provider?() end)
      assert [%{"execution_id" => ^id}] = entries("capability_intent")
      restart()
      :ok = :sys.resume(ExOS.Providers)
      # Nobody knows that it was not sent, so the provider is asked until its time is over.
      assert Repo.get!(Execution, id).current_state == "running"
      start_follower(stand.root)
      ends(key, id, "indeterminate")
      assert IncusStand.creates(stand) == 0
    end

    test "while Incus creates: the receipt says how it ended", ctx do
      %{key: key, stand: stand} = ctx
      id = creating(stand, key)
      stop_follower()
      restart()
      assert Repo.get!(Execution, id).current_state == "running"
      :ok = IncusStand.answer(stand, :accept)
      start_follower(stand.root)
      reaches(id, "running", native())
      :ok = IncusStand.finish(stand, 200)
      ends(key, id, "succeeded")
      assert IncusStand.creates(stand) == 1
    end

    test "after Incus accepted: it is followed to its end", %{key: key, stand: stand} do
      id = waits(key)
      approve(key, id)
      reaches(id, "running", native())
      stop_follower()
      restart()
      :ok = IncusStand.finish(stand, 200)
      start_follower(stand.root)
      ends(key, id, "succeeded")
      assert IncusStand.creates(stand) == 1
    end
  end

  describe "the provider stops" do
    test "while the write waits: its plan is refused after the restart", ctx do
      id = waits(ctx.key)
      stand = IncusStand.kill_provider(ctx.stand)
      inactive()
      stand = IncusStand.start_provider(stand)
      active()
      approve(ctx.key, id)
      ends(ctx.key, id, "not_submitted", "provider_refused")
      assert IncusStand.creates(stand) == 0
    end

    test "after the approval and before the submission", %{key: key, stand: stand} do
      id = waits(key)
      approved(key, id)
      stand = IncusStand.kill_provider(stand)
      go_on(id)
      ends(key, id, "not_submitted", "provider_unavailable")
      assert IncusStand.creates(stand) == 0
    end

    test "while Incus creates: the write is indeterminate and not repeated", ctx do
      %{key: key, stand: stand} = ctx
      id = creating(stand, key)
      stand = IncusStand.kill_provider(stand)
      :ok = IncusStand.answer(stand, :accept)
      assert ended(id) == "running"
      stand = IncusStand.start_provider(stand)
      ends(key, id, "indeterminate")
      assert IncusStand.creates(stand) == 1
    end

    test "after Incus accepted: the write ends with its operation", ctx do
      %{key: key, stand: stand} = ctx
      id = waits(key)
      approve(key, id)
      reaches(id, "running", native())
      stand = IncusStand.kill_provider(stand)
      :ok = IncusStand.finish(stand, 200)
      stand = IncusStand.start_provider(stand)
      ends(key, id, "succeeded")
      assert IncusStand.creates(stand) == 1
    end

    test "and ExOS too, while Incus creates", %{key: key, stand: stand} do
      id = creating(stand, key)
      stop_follower()
      stand = IncusStand.kill_provider(stand)
      restart()
      :ok = IncusStand.answer(stand, :accept)
      stand = IncusStand.start_provider(stand)
      start_follower(stand.root)
      ends(key, id, "indeterminate")
      assert IncusStand.creates(stand) == 1
    end

    test "and loses its records: the write is indeterminate and not repeated", ctx do
      %{key: key, stand: stand} = ctx
      # The create has to be at Incus before this time is over, also on a slow machine.
      submit_within(10_000)
      id = creating(stand, key)
      stand = IncusStand.kill_provider(stand)
      :ok = IncusStand.answer(stand, :accept)
      state = stand.env["STATE_DIRECTORY"]
      for file <- File.ls!(state), do: File.rm_rf!(Path.join(state, file))
      stand = IncusStand.start_provider(stand)
      ends(key, id, "indeterminate")
      assert IncusStand.creates(stand) == 1
    end
  end

  describe "the answer of Incus" do
    test "gets lost: the write is indeterminate and not repeated", %{key: key, stand: stand} do
      :ok = IncusStand.answer(stand, :hang_up)
      id = waits(key)
      approve(key, id)
      ends(key, id, "indeterminate")
      restart()
      assert IncusStand.creates(stand) == 1
    end

    test "is a refusal: the write was not submitted", %{key: key, stand: stand} do
      :ok = IncusStand.answer(stand, :refuse)
      id = waits(key)
      approve(key, id)
      ends(key, id, "not_submitted", "provider_refused")
      assert IncusStand.creates(stand) == 1
    end
  end

  test "deliveries and approvals at the same time lead to one create", ctx do
    %{key: key, stand: stand} = ctx
    body = create(@input)
    # Twice at once, and once more in the middle of everything.
    deliver = fn -> Task.async(fn -> ExOS.Executions.submit(admitted(key, body), body) end) end
    [{:ok, %{id: id}}, {:ok, %{id: id}}] = Task.await_many([deliver.(), deliver.()], 15_000)

    decide = fn -> Task.async(fn -> decide(key, id, decision(id, "approve")) end) end
    answers = Task.await_many([decide.(), decide.()], 15_000)
    assert answers == [{:ok, "approve"}, {:ok, "approve"}]
    assert {:ok, %{id: ^id}} = Task.await(deliver.(), 15_000)
    reaches(id, "running", native())
    :ok = IncusStand.finish(stand, 200)
    ends(key, id, "succeeded")
    assert {:ok, %{id: ^id}} = Task.await(deliver.(), 15_000)
    assert IncusStand.creates(stand) == 1
  end

  test "approvals that race with the expiry create once or not at all", ctx do
    %{key: key, stand: stand} = ctx
    # The two with a certain end do not race: one has minutes, and one is over.
    in_time = waits(key, %{@input | "name" => "in-time"})
    assert decide_and_count(stand, key, in_time) == {"running", 1}

    # All of them wait before the first one expires, and then they expire one after another.
    expire_after(10_000)

    racing =
      for early <- [40, 20, 15, 10, 7, 5, 3, 2, 1, 0] do
        id = waits(key, %{@input | "name" => "web-#{early}"})
        Process.sleep(300)
        {id, early}
      end

    late = waits(key, %{@input | "name" => "late"})

    # From a little before the expiry to the expiry, in milliseconds. A slow machine is only
    # later, so each of them may create or not.
    for {id, early} <- racing do
      left = Repo.get!(Approval, id).expires_at - System.os_time(:millisecond) - early
      Process.sleep(max(left, 0))
      assert decide_and_count(stand, key, id) in [{"running", 1}, {"not_submitted", 0}]
    end

    expired(late)
    assert decide_and_count(stand, key, late) == {"not_submitted", 0}
    assert {:ok, _} = Replay.verify()
  end

  describe "the size of the disk" do
    test "reaches the policy, the person who approves and the reservation", ctx do
      %{key: key, stand: stand} = ctx
      id = waits(key)
      request = Repo.get!(Entry, Repo.get!(Approval, id).request_sequence)
      preview = Jason.decode!(open_content(request))["preview"]
      assert preview["devices"]["root"]["size"] == "10GiB"
      approve(key, id)
      reaches(id, "running", native())

      assert [%{"reservation" => reservation}] = entries("capability_intent")
      assert reservation == %{"cpu" => 2, "memory_bytes" => 1_073_741_824, "disk_bytes" => @disk}
      assert IncusStand.creates(stand) == 1
    end

    test "above the limit or not known: the create is refused", %{key: key, stand: stand} do
      allow(%{"limits" => %{@limits | "disk_bytes" => @disk - 1}})
      not_permitted(key, @input)

      # However high the limit is, a size that nobody stated is not within it.
      allow(%{"limits" => %{@limits | "disk_bytes" => 1_000 * @disk}})
      root = %{"type" => "disk", "path" => "/", "pool" => "default"}
      with_root = &Map.put(@input, "devices", %{"root" => &1})
      not_permitted(key, with_root.(root))
      assert entries("approval_requested") == []
      assert waits(key, with_root.(Map.put(root, "size", "20GiB")))

      # A grant without a limit for the disk does not cover the size.
      allow(%{"limits" => Map.delete(@limits, "disk_bytes")})
      not_permitted(key, @input)
      assert IncusStand.creates(stand) == 0
    end

    test "is compared with what the host can give", %{key: key, stand: stand} do
      allow(%{}, %{"capacity" => [room(@disk - 1)]})
      receipt = json_response(submit(key, create(@input)), 202)
      assert %{"stage" => "not_submitted", "reason" => "capacity_exceeded"} = receipt
      assert [%{"capacity" => exceeded}] = entries("capability_denied")

      assert exceeded == %{
               "disk_bytes" => %{
                 "requested" => @disk,
                 "limit" => @disk - 1,
                 "used" => 0,
                 "reserved" => 0,
                 "left" => @disk - 1
               }
             }

      assert IncusStand.creates(stand) == 0
    end
  end

  # The provider counts the instances on the scripted Incus, and ExOS compares the sums.
  describe "on a target with a capacity" do
    setup %{stand: stand} do
      allow(%{}, %{"capacity" => [room(3 * @disk)]})
      # Two of the owner. The stopped one counts with its disk only, and nobody knows the
      # size of the other.
      unlimited = %{instance("unlimited", 103) | "expanded_config" => %{}}
      :ok = IncusStand.change(stand, [:instances], [instance("stopped", 102), unlimited])
    end

    test "a create that fits runs after the approval", %{key: key, stand: stand} do
      id = waits(key)
      request = Repo.get!(Entry, Repo.get!(Approval, id).request_sequence)
      comparison = Jason.decode!(open_content(request))["comparison"]

      assert comparison["use"] ==
               %{"instances" => 2, "cpu" => 1, "memory_bytes" => @gib, "disk_bytes" => @disk}

      # The scripted machine has little room, and no normal is set.
      assert comparison["asks_because"] == ~w(no_normal unlimited_instance low_memory low_disk)

      approve(key, id)
      reaches(id, "running", native())
      :ok = IncusStand.finish(stand, 200)
      ends(key, id, "succeeded")
      assert IncusStand.creates(stand) == 1
    end

    test "one above it is refused, and nobody is asked", %{key: key, stand: stand} do
      full = for name <- ~w(a b c), do: instance(name, 102)
      :ok = IncusStand.change(stand, [:instances], full)
      receipt = json_response(submit(key, create(@input)), 202)
      assert %{"stage" => "not_submitted", "reason" => "capacity_exceeded"} = receipt
      assert entries("approval_requested") == []

      # The room for the memory is not the reason, because all of them are stopped.
      assert [%{"capacity" => %{"disk_bytes" => disk} = exceeded}] = entries("capability_denied")
      assert map_size(exceeded) == 1
      assert %{"used" => used, "requested" => @disk, "left" => 0} = disk
      assert used == 3 * @disk

      # Running ones take the memory. This one has all but half of a GiB.
      large = put_in(instance("large", 103), ["expanded_config", "limits.memory"], "7680MiB")
      :ok = IncusStand.change(stand, [:instances], [large])
      receipt = json_response(submit(key, create(@input)), 202)
      assert %{"stage" => "not_submitted", "reason" => "capacity_exceeded"} = receipt
      assert %{"capacity" => exceeded} = List.last(entries("capability_denied"))
      assert %{"memory_bytes" => %{"left" => left}} = exceeded
      assert {map_size(exceeded), left} == {1, div(@gib, 2)}
      assert IncusStand.creates(stand) == 0
    end

    test "one whose room is gone when it is approved is refused", %{key: key, stand: stand} do
      id = waits(key)
      :ok = IncusStand.change(stand, [:instances], for(n <- 1..3, do: instance("i#{n}", 103)))
      approve(key, id)
      ends(key, id, "not_submitted", "capacity_exceeded")
      assert IncusStand.creates(stand) == 0
    end

    for {name, path, value} <- [
          {"that Incus refuses", [:instances], quote(do: {500, %{"type" => "error"}})},
          {"with an instance of no project", [:instances],
           quote(do: [Map.delete(instance("lost", 103), "project")])},
          {"without the project, which was closed", [:certificates, "provider", "projects"], []}
        ] do
      test "an answer #{name} admits nothing", %{key: key, stand: stand} do
        id = waits(key)
        :ok = IncusStand.change(stand, unquote(path), unquote(value))
        approve(key, id)
        ends(key, id, "not_submitted", "provider_unavailable")
        assert IncusStand.creates(stand) == 0
      end
    end
  end

  # An instance as Incus lists it, with 1 CPU, 1 GiB of memory and the disk of the create.
  defp instance(name, status) do
    %{
      "name" => name,
      "project" => "agents",
      "type" => "container",
      "status_code" => status,
      "expanded_config" => %{"limits.cpu" => "1", "limits.memory" => "1GiB"},
      "expanded_devices" => %{
        "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "10GiB"}
      }
    }
  end

  defp not_permitted(key, input) do
    receipt = json_response(submit(key, create(input)), 202)
    assert %{"stage" => "not_submitted", "reason" => "not_permitted"} = receipt
    denial = %{"policy_layer" => "baseline", "policy_reason" => "not_granted"}
    assert Map.take(List.last(entries("capability_denied")), Map.keys(denial)) == denial
  end

  defp room(disk) do
    %{
      "target" => host_id(),
      "memory_bytes" => 8_589_934_592,
      "disk_bytes" => disk,
      "keep_free_memory_bytes" => 1,
      "keep_free_disk_bytes" => 1
    }
  end

  # Approves the write. Returns its state after that, and how many creates came to Incus.
  defp decide_and_count(stand, key, id) do
    before = IncusStand.creates(stand)
    answer = decide(key, id, decision(id, "approve"))
    until(fn -> Elixir.Registry.lookup(Pending.Names, id) == [] end)
    execution = Repo.get!(Execution, id)

    if execution.current_state == "running",
      do: assert(answer == {:ok, "approve"}),
      else: assert(execution.reason == "expired")

    {execution.current_state, IncusStand.creates(stand) - before}
  end

  describe "no create arrives" do
    test "for a denial, an expired approval or an expired deadline", ctx do
      %{key: key, stand: stand} = ctx
      denied = waits(key)
      assert decide(key, denied, decision(denied, "deny")) == {:ok, "deny"}
      ends(key, denied, "not_submitted", "approval_denied")

      expire_after(10_000)
      late = waits(key)
      approved(key, late)
      expired(late)
      go_on(late)
      ends(key, late, "not_submitted", "expired")
      assert IncusStand.creates(stand) == 0
    end

    for {name, change} <- [
          {"a changed policy", quote(do: allow(%{"instance_types" => ["virtual-machine"]}))},
          {"a withdrawn grant", quote(do: allow(%{}, %{"grants" => []}))}
        ] do
      test "after #{name}, before the decision or after it", %{key: key, stand: stand} do
        [early, late] = for _ <- 1..2, do: waits(key)
        approved(key, late)
        unquote(change)
        go_on(late)
        ends(key, late, "not_submitted", "not_permitted")
        assert {409, "plan_not_allowed"} = decide(key, early, decision(early, "approve"))
        assert ended(early) == "not_submitted"
        assert IncusStand.creates(stand) == 0
      end
    end

    test "for a disabled provider", %{key: key, stand: stand} do
      id = waits(key)
      approved(key, id)
      File.rm!(Path.join([stand.root, "providers.d", "exos-incus.json"]))
      until(fn -> ExOS.Providers.status() == %{} end)
      go_on(id)
      ends(key, id, "not_submitted", "provider_unavailable")
      refused(submit(key, create(@input)), 403, "execution_forbidden")
      assert IncusStand.creates(stand) == 0
    end
  end

  # Runs `fun` once, in the process that has just made the execution running.
  defp after_intent(fun) do
    :telemetry.attach(
      "after-intent",
      [:ex_os, :repo, :query],
      fn _, _, %{query: query}, _ ->
        if query =~ ~s(UPDATE "executions") do
          :telemetry.detach("after-intent")
          fun.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("after-intent") end)
  end

  # Whether a dispatch waits for the answer to its last check.
  defp checks_provider? do
    {:messages, messages} = Process.info(Process.whereis(ExOS.Providers), :messages)
    workers = Task.Supervisor.children(ExOS.DispatchWorkers)

    Enum.any?(messages, fn
      {:"$gen_call", {pid, _}, _} -> pid in workers
      _ -> false
    end)
  end
end
