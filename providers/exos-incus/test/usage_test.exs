defmodule ExOS.Incus.UsageTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  import ExUnit.CaptureLog
  alias ExOS.Incus.Contracts
  alias ExOS.Incus.ScriptedIncus, as: Incus

  @gib 1_073_741_824
  @empty %{
    "instances" => 0,
    "running" => 0,
    "unlimited" => 0,
    "cpu" => 0,
    "memory_bytes" => 0,
    "memory_running_bytes" => 0,
    "disk_bytes" => 0
  }

  # An instance with 2 CPUs, 1 GiB of memory and 10 GiB of disk.
  defp instance(name, changes \\ %{}), do: Incus.instance(name, Map.merge(sized(), changes))

  defp sized(config \\ %{}, root \\ %{}) do
    config = Map.merge(%{"limits.cpu" => "2", "limits.memory" => "1GiB"}, config)
    root = Map.merge(%{"type" => "disk", "path" => "/", "pool" => "default"}, root)

    %{
      "expanded_config" => config,
      "expanded_devices" => %{"root" => Map.put_new(root, "size", "10GiB")}
    }
  end

  defp stopped, do: %{"status" => "Stopped", "status_code" => 102}

  # An Incus whose certificate covers these projects, which are all restricted.
  defp with_projects(names, instances) do
    Incus.start(%{
      instances: instances,
      projects: Map.new(names, &{&1, %{"config" => %{"restricted" => "true"}}}),
      certificates: %{"provider" => trusted(names)}
    })
  end

  defp trusted(names), do: %{"type" => "client", "restricted" => true, "projects" => names}

  defp namespaces!(incus) do
    assert {200, _, %{"namespaces" => namespaces}} = usage(provider(incus))
    namespaces
  end

  defp free(changes, instances \\ []) do
    incus = Incus.start(Map.put(changes, :instances, instances))
    assert {200, _, %{"namespaces" => _, "free" => free}} = usage(provider(incus))
    free
  end

  defp refusal({422, _, %{"error" => %{"kind" => "usage_refused", "refusal" => refusal}}}),
    do: refusal["kind"]

  test "every instance counts, whoever made it, running or not" do
    incus =
      with_projects(~w(agents empty), [
        instance("of-the-agent"),
        # The provider does not ask who made one, and nothing in the record says it.
        instance("of-the-owner", %{"type" => "virtual-machine"} |> Map.merge(machine())),
        instance("stopped", stopped())
      ])

    assert {200, _, answer} = usage(provider(incus))

    assert answer == %{
             "namespaces" => %{
               "agents" => %{
                 "instances" => 3,
                 "running" => 2,
                 "unlimited" => 0,
                 "cpu" => 6,
                 "memory_bytes" => 3 * @gib,
                 "memory_running_bytes" => 2 * @gib,
                 "disk_bytes" => 32 * @gib
               },
               "empty" => @empty
             },
             "free" => %{"memory_bytes" => 10_000, "disk_bytes" => 800_000}
           }

    assert Incus.writes(incus) == []
  end

  # The state of a virtual machine has a volume of its own.
  defp machine, do: sized(%{}, %{"size.state" => "2GiB"})

  test "only a stopped instance does not count as running" do
    # Frozen keeps its memory. Error can also mean that Incus could not ask.
    codes = %{"Running" => 103, "Frozen" => 110, "Error" => 112, "Ready" => 113, "New" => 999}

    instances =
      for {status, code} <- codes,
          do: instance(status, %{"status" => status, "status_code" => code})

    incus = with_projects(["agents"], [instance("off", stopped()) | instances])
    assert %{"agents" => use} = namespaces!(incus)
    assert %{"instances" => 6, "running" => 5} = use
    assert {use["memory_bytes"], use["memory_running_bytes"]} == {6 * @gib, 5 * @gib}
  end

  test "the limits are those after the profiles" do
    own = %{"config" => %{"limits.memory" => "1GiB"}, "devices" => %{}}
    expanded = sized(%{"limits.memory" => "3GiB"}, %{"size" => "20GiB"})
    incus = with_projects(["agents"], [instance("web", Map.merge(own, expanded))])

    assert %{"agents" => %{"memory_bytes" => memory, "disk_bytes" => disk}} = namespaces!(incus)
    assert {memory, disk} == {3 * @gib, 20 * @gib}
  end

  for {name, changes} <- [
        {"CPUs", quote(do: sized(%{"limits.cpu" => ""}))},
        {"memory", quote(do: sized(%{"limits.memory" => ""}))},
        {"memory but one that it may exceed",
         quote(do: sized(%{"limits.memory.enforce" => "soft"}))},
        {"memory but a share of the host", quote(do: sized(%{"limits.memory" => "50%"}))},
        {"disk", quote(do: sized(%{}, %{"size" => ""}))},
        {"disk until it starts again",
         quote(do: sized(%{"volatile.root.apply_quota" => "true"}))},
        {"settings that Incus could read",
         quote(do: %{"expanded_config" => nil, "expanded_devices" => nil})}
      ] do
    test "an instance without a limit for #{name} is unlimited and in no amount" do
      without = instance("without", unquote(changes))
      incus = with_projects(["agents"], [without, instance("web")])

      assert namespaces!(incus)["agents"] == %{
               "instances" => 2,
               "running" => 2,
               "unlimited" => 1,
               "cpu" => 2,
               "memory_bytes" => @gib,
               "memory_running_bytes" => @gib,
               "disk_bytes" => 10 * @gib
             }
    end
  end

  test "64 projects fit into the answer, and each costs one request" do
    names = for n <- 1..64, do: String.pad_trailing("project-#{n}-", 63, "x")
    instances = for name <- names, n <- 1..3, do: instance("i#{n}", %{"project" => name})
    asked = fn incus -> length(Incus.requests(incus)) end

    many = with_projects(names, instances)
    assert {200, headers, %{"namespaces" => namespaces}} = usage(provider(many))
    assert Enum.sort(Map.keys(namespaces)) == Enum.sort(names)
    assert Enum.all?(namespaces, fn {_, use} -> use["instances"] == 3 and use["cpu"] == 6 end)
    assert String.to_integer(headers["content-length"]) < 262_144

    one = with_projects(["agents"], [])
    namespaces!(one)
    assert {asked.(one), asked.(many)} == {7 + 1, 7 + 64}

    # More than the answer may have is not cut off.
    more = with_projects(["one-more" | names], [])
    assert refusal(usage(provider(more))) == "too_many_projects"
  end

  test "instances outside the certificate's projects are not there" do
    incus = Incus.start(%{instances: [instance("web"), instance("x", %{"project" => "default"})]})
    assert %{"agents" => %{"instances" => 1}} = namespaces = namespaces!(incus)
    assert map_size(namespaces) == 1
  end

  describe "a project that changes in between" do
    # Changes the certificate's projects as soon as this request arrives for the `n`th time.
    defp meanwhile(incus, path, n, projects) do
      counter = :counters.new(1, [])

      Incus.change(incus, [:before], fn
        {"GET", ^path, _, _} ->
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) == n,
            do: Incus.change(incus, [:certificates, "provider"], trusted(projects))

        _ ->
          :ok
      end)
    end

    setup do
      instances = for name <- ~w(agents other), do: instance("web", %{"project" => name})
      {:ok, incus: with_projects(~w(agents other), instances)}
    end

    # Incus then lists nothing for it, which must not look like an empty project.
    test "closed before the list: it is missing and does not count as empty", %{incus: incus} do
      meanwhile(incus, "/1.0/instances", 1, ["other"])
      assert %{"other" => %{"instances" => 1}} = namespaces = namespaces!(incus)
      refute Map.has_key?(namespaces, "agents")
    end

    test "closed after the list: it is missing too", %{incus: incus} do
      meanwhile(incus, "/1.0/projects", 2, ["other"])
      assert Map.keys(namespaces!(incus)) == ["other"]
    end

    test "opened after the list: it is missing until the next question", %{incus: incus} do
      Incus.change(incus, [:certificates, "provider"], trusted(["other"]))
      meanwhile(incus, "/1.0/projects", 2, ~w(agents other))
      provider = provider(incus)
      assert {200, _, %{"namespaces" => namespaces}} = usage(provider)
      assert Map.keys(namespaces) == ["other"]
      assert {200, _, %{"namespaces" => %{"agents" => use}}} = usage(provider)
      assert use["instances"] == 1
    end

    test "all of them closed: nothing is in the answer", %{incus: incus} do
      meanwhile(incus, "/1.0/instances", 1, [])
      assert namespaces!(incus) == %{}
    end
  end

  describe "there is no answer" do
    test "if Incus refuses the list or sends half of it" do
      for {answer, kind} <- [
            {Incus.refusal(500), "native"},
            {Incus.refusal(403), "native"},
            {{200, %{"type" => "sync", "status_code" => 200, "metadata" => nil}},
             "incus_unavailable"},
            {{200, %{"type" => "sync", "status_code" => 200, "metadata" => [nil]}},
             "incus_unavailable"}
          ] do
        incus = Incus.start(%{instances: answer})
        assert refusal(usage(provider(incus))) == kind
      end
    end

    test "if an instance does not say its project" do
      lost = Map.delete(instance("lost"), "project")
      incus = Incus.start(%{instances: [instance("web"), lost]})
      assert refusal(usage(provider(incus))) == "incus_unavailable"
    end

    test "if the list is larger than the provider accepts" do
      large = instance("web", %{"description" => String.duplicate("x", 8_388_608)})
      incus = Incus.start(%{instances: [large]})
      assert refusal(usage(provider(incus))) == "native_too_large"
    end

    test "if the certificate is not restricted" do
      unrestricted = %{"type" => "client", "restricted" => false}
      incus = Incus.start(%{certificates: %{"provider" => unrestricted}})
      assert refusal(usage(provider(incus))) == "unrestricted_credential"
      refute Enum.any?(Incus.requests(incus), &(elem(&1, 1) == "/1.0/instances"))
    end

    test "if Incus is late" do
      incus = Incus.start()
      Incus.change(incus, [:before], &late/1)
      answer = usage(provider(incus), %{}, 1_500)
      assert refusal(answer) == "incus_unavailable"
    end

    defp late({_, "/1.0/instances", _, _}), do: Process.sleep(2_000)
    defp late(_), do: :ok
  end

  describe "what is free" do
    test "is not known if Incus does not say it" do
      for changes <- [
            %{resources: Incus.refusal(403)},
            %{resources: %{}},
            %{resources: %{"memory" => nil}},
            %{resources: %{"memory" => %{"total" => 10}}},
            %{resources: %{"memory" => %{"total" => 10, "used" => 11}}},
            %{resources: %{"memory" => %{"total" => 0, "used" => 0}}},
            %{pools: %{"default" => Incus.refusal(500)}},
            %{pools: %{"default" => %{"space" => %{"total" => 10}}}},
            %{pools: %{}}
          ],
          do: assert(free(changes) == nil)
    end

    test "is not known if there are several pools, also if Incus lists only one" do
      assert free(%{pools: pools(~w(default second))}) == nil

      assert free(%{}, [instance("web")]) == %{"memory_bytes" => 10_000, "disk_bytes" => 800_000}
      assert free(%{}, [instance("web", sized(%{}, %{"pool" => "hidden"}))]) == nil
    end

    defp pools(names), do: Map.new(names, &{&1, Incus.default([:pools, "default"])})

    # The `free` of an Incus with the pools `first` and `second` and these projects, of which
    # the certificate has all but `default`. Each project has its part of the configuration.
    defp free_with(configs, changes \\ %{}) do
      projects =
        Map.new(configs, fn {name, config} ->
          {name, %{"config" => Map.put(config, "restricted", "true")}}
        end)

      incus =
        %{
          instances: [],
          pools: pools(~w(first second)),
          projects: projects,
          certificates: %{"provider" => trusted(Map.keys(projects) -- ["default"])}
        }
        |> Map.merge(changes)
        |> Incus.start()

      assert {200, _, %{"free" => free}} = usage(provider(incus))
      {free, for({_, "/1.0/storage-pools", query, _} <- Incus.requests(incus), do: query)}
    end

    # Both ways in which a project can be kept from a pool.
    defp without(pool, "a limit of 0"), do: %{"limits.disk.pool.#{pool}" => "0"}

    defp without(pool, "a list of others"),
      do: %{"restricted.storage-pools.access" => hd(~w(first second) -- [pool])}

    defp without(pool), do: without(pool, "a limit of 0")

    for way <- ["a limit of 0", "a list of others"] do
      test "does not depend on a pool that #{way} hides from the default project" do
        without = &without(&1, unquote(way))

        # An agent can still use both, although nothing is on the second one.
        assert {nil, _} = free_with(%{"default" => without.("second"), "agents" => %{}})

        # The only pool of the agents is the hidden one.
        pools = Map.put(pools(["first"]), "second", space(50, 20))
        configs = %{"default" => without.("second"), "agents" => without.("first")}
        assert {free, [%{"project" => "agents"}]} = free_with(configs, %{pools: pools})
        assert free == %{"memory_bytes" => 10_000, "disk_bytes" => 30}
      end
    end

    defp space(total, used), do: %{"space" => %{"total" => total, "used" => used}}

    test "is not known if each project has another pool" do
      configs = %{"a" => without("first"), "b" => without("second")}
      assert {nil, [%{"project" => "a"}, %{"project" => "b"}]} = free_with(configs)
    end

    test "is not known if Incus refuses the pools of one project" do
      configs = Map.new(~w(a b c), &{&1, without("second")})
      assert {%{}, [_, _, _]} = free_with(configs)

      for name <- ~w(a b c), status <- [403, 500] do
        lists = %{name => Incus.refusal(status)}
        assert {nil, _} = free_with(configs, %{pool_lists: lists})
      end
    end

    test "is not known without a project, also if an instance names a pool" do
      incus = with_projects(["agents"], [instance("web")])

      # Closed after the list, so that the instance is in it.
      Incus.change(incus, [:before], fn {_, path, _, _} ->
        if path == "/1.0/projects" and Enum.any?(Incus.requests(incus), &listed?/1),
          do: Incus.change(incus, [:certificates, "provider"], trusted([]))
      end)

      assert {200, _, %{"namespaces" => none, "free" => nil}} = usage(provider(incus))
      assert none == %{}
    end

    defp listed?({_, path, _, _}), do: path == "/1.0/instances"

    test "takes no further question once there are two pools" do
      configs = Map.new(1..64, &{"p#{&1}", %{}})
      assert {nil, [_]} = free_with(configs)

      # Two pools on which there are instances need no question at all.
      on = &instance(&1, Map.put(sized(%{}, %{"pool" => &1}), "project", "p1"))
      two = Enum.map(~w(first second), on)
      assert {nil, []} = free_with(configs, %{instances: two})
    end

    test "is not known if the time is over, and the sums are still there" do
      incus = with_projects(~w(agents other), [instance("web")])

      Incus.change(incus, [:before], fn
        {_, "/1.0/storage-pools", %{"project" => "other"}, _} -> Process.sleep(4_000)
        _ -> :ok
      end)

      assert {200, _, answer} = usage(provider(incus), %{}, 3_000)
      assert %{"namespaces" => %{"agents" => %{"instances" => 1}}, "free" => nil} = answer
    end

    test "is not known for a cluster, where Incus answers for one machine" do
      incus = Incus.start()
      Incus.change(incus, [:server, "environment"], %{"server_clustered" => true})
      assert {200, _, %{"free" => nil}} = usage(provider(incus))
    end
  end

  test "nothing of an instance is in the answer, an error or a log" do
    secret = "marked-secret"
    config = %{"environment.TOKEN" => secret, "limits.cpu" => "2", "limits.memory" => "1GiB"}

    changes = %{
      "description" => secret,
      "config" => config,
      "expanded_config" => config,
      "expanded_devices" => %{secret => %{"type" => "disk", "path" => "/", "source" => secret}}
    }

    one = instance(secret, changes)

    broken =
      instance(secret, %{changes | "expanded_config" => %{"environment.TOKEN" => [secret]}})

    lost = Map.delete(one, "project")

    log =
      capture_log(fn ->
        for instances <- [[one], [broken], [lost], Incus.refusal(500, secret)] do
          answer = usage(provider(Incus.start(%{instances: instances})))
          refute inspect(answer, limit: :infinity) =~ secret
        end
      end)

    refute log =~ secret
  end

  test "the question is for ExOS, and no operation" do
    refute Enum.any?(Map.keys(Contracts.document()["paths"]), &(&1 =~ "usage"))
  end
end
