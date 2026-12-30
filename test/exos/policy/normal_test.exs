defmodule ExOS.Policy.NormalTest do
  @moduledoc """
  What the approval `normal` of a grant means for a decision, alone and beside the other
  values. No normal approves anything yet.
  """
  use ExOS.ConnCase

  import ExOS.PolicyFixtures

  import ExOS.GovernedWriteCase,
    only: [approve: 2, ended: 1, entries: 1, governed_writes: 1, submitted: 1]

  alias ExOS.Executions.Execution
  alias ExOS.{GovernedFixture, Policy, Repo}
  alias ExOS.Policy.{Containment, Grant, Store}

  @now 1_700_000_000_000
  @values ~w(always normal restricted)
  @names ~w(agents builds)
  @room %{
    "target" => "exos-vz-1",
    "memory_bytes" => 3_221_225_472,
    "disk_bytes" => 53_687_091_200,
    "keep_free_memory_bytes" => 1_073_741_824,
    "keep_free_disk_bytes" => 5_368_709_120
  }

  # `{approval, namespaces}` for each grant of a document. They cover the read below.
  defp documents(kind, sets) do
    extra = if kind == "baseline", do: %{"capacity" => [@room]}, else: %{}

    for set <- sets do
      grants =
        for {{approval, names}, n} <- Enum.with_index(set) do
          grant(%{
            "id" => "g#{n}",
            "operations" => ["incus_instance_get"],
            "limits" => %{},
            "approval" => approval,
            "namespaces" => names
          })
        end

      {set, document(kind, Map.put(extra, "grants", grants))}
    end
  end

  defp compose(baseline, owner) do
    {:ok, policy} = Policy.compose(:baseline, "installation-1", [baseline, owner])
    policy
  end

  defp both(baseline, owner) do
    policy(:baseline, %{
      baseline: %{
        "grants" => [grant(%{"approval" => baseline})],
        "capacity" => [@room]
      },
      owner_grants: %{"grants" => [grant(%{"approval" => owner})]}
    })
  end

  # As a provider's read arrives at the policy.
  defp read(name \\ nil) do
    plan(%{
      operation: "incus_instance_get",
      plan_digest: nil,
      namespace: name,
      image: nil,
      instance_type: nil,
      profiles: [],
      networks: [],
      config: [],
      devices: [],
      limits: %{}
    })
  end

  test "a list has a namespace exactly if a read there needs no approval" do
    places = [["agents"], ["builds"], @names]
    ones = for value <- @values, names <- places, do: {value, names}
    # Two grants in each document, in both orders and overlapping in every way.
    sets = for one <- ones, other <- ones, do: [one, other]

    seen =
      for {left, baseline} <- documents("baseline", sets),
          {right, owner} <- documents("owner_grants", sets) do
        policy = compose(baseline, owner)
        listed = Policy.namespaces(policy, read(), @now)

        free =
          for name <- @names,
              match?({:allow, %{approver: nil}}, Policy.evaluate(policy, read(name), nil, @now)),
              do: name

        assert listed == free, inspect({left, right})

        # The rule itself, from what the grants say.
        for name <- @names do
          here = for {value, names} <- left ++ right, name in names, do: value

          open? =
            Enum.any?(left, &(name in elem(&1, 1))) and Enum.any?(right, &(name in elem(&1, 1)))

          assert name in listed == (open? and Enum.uniq(here) == ["restricted"])
        end

        listed
      end

    assert Enum.sort(Enum.uniq(seen)) == [[], ["agents"], @names, ["builds"]]
  end

  test "a grant with `normal` closes its namespace for reads, and only that one" do
    for reads <- [["agents"], @names] do
      [{_, baseline}] =
        documents("baseline", [[{"restricted", @names}, {"normal", ["agents"]}]])

      [{_, owner}] = documents("owner_grants", [[{"restricted", reads}]])
      policy = compose(baseline, owner)
      assert Policy.namespaces(policy, read(), @now) == reads -- ["agents"]

      assert {:approval_required, _} = Policy.evaluate(policy, read("agents"), nil, @now)
    end
  end

  test "a write in it may still be asked for" do
    caller = %{gateway: "macus", principal: "agent:claude", target: target()}

    for baseline <- @values, owner <- @values do
      policy = both(baseline, owner)
      assert Policy.granted_namespaces(policy, caller, "incus_instance_create") == ["agents"]
    end
  end

  test "no value lets a write through that needs a person, and a person can approve each" do
    risky = %{config: [%{key: "limits.cpu", restricted: true}]}

    for baseline <- @values, owner <- @values, change <- [%{}, risky] do
      policy = both(baseline, owner)
      request = plan(change)
      decision = Policy.evaluate(policy, request, nil, @now)

      if {baseline, owner, change} == {"restricted", "restricted", %{}},
        do: assert({:allow, %{approver: nil}} = decision),
        else: assert({:approval_required, _} = decision)

      assert {:allow, _} = Policy.evaluate(policy, request, approval(), @now)
    end
  end

  describe "the disk" do
    @caps %{"cpu" => 4, "memory_bytes" => 8_589_934_592}
    @sized Map.put(@caps, "disk_bytes", 10_737_418_240)

    defp capped(baseline, owner) do
      policy(:baseline, %{
        baseline: %{
          "grants" => [grant(%{"approval" => "normal", "limits" => baseline})],
          "capacity" => [@room]
        },
        owner_grants: %{"grants" => [grant(%{"approval" => "normal", "limits" => owner})]}
      })
    end

    defp create(policy, limits),
      do: Policy.evaluate(policy, plan(%{limits: limits}), approval(), @now)

    test "that no document limits changes nothing until a create states it" do
      policy = capped(@caps, @caps)
      assert {:allow, _} = create(policy, @caps)
      denial = %{reason: :not_granted, layer: :baseline, violations: [limits: ["disk_bytes"]]}
      assert create(policy, @sized) == {:deny, denial}
    end

    test "has to be stated and within the limit of both documents" do
      policy = capped(@sized, Map.put(@caps, "disk_bytes", 5))
      assert {:allow, _} = create(policy, Map.put(@caps, "disk_bytes", 5))

      for {limits, layer} <- [
            {@caps, :baseline},
            {Map.put(@caps, "disk_bytes", nil), :baseline},
            {Map.put(@caps, "disk_bytes", 10_737_418_241), :baseline},
            {Map.put(@caps, "disk_bytes", 6), :owner_grants}
          ] do
        denial = %{reason: :not_granted, layer: layer, violations: [limits: ["disk_bytes"]]}
        assert create(policy, limits) == {:deny, denial}, inspect(limits)
      end
    end

    test "that only one document limits closes every create" do
      for {policy, limits, layer} <- [
            {capped(@sized, @caps), @sized, :owner_grants},
            {capped(@sized, @caps), @caps, :baseline},
            {capped(@caps, @sized), @sized, :baseline},
            {capped(@caps, @sized), @caps, :owner_grants}
          ] do
        assert {:deny, %{layer: ^layer}} = create(policy, limits)
      end
    end
  end

  describe "the limits of both documents" do
    # Every choice of names, and for each name an amount below, at and above the other cap.
    defp amounts do
      for cpu <- [nil, 1, 2], memory <- [nil, 1, 2], disk <- [nil, 1, 2] do
        for {name, value} <- [{"cpu", cpu}, {"memory_bytes", memory}, {"disk_bytes", disk}],
            value,
            into: %{},
            do: {name, value}
      end
    end

    defp limited(kind, limits) do
      grants =
        for {limits, n} <- Enum.with_index(limits),
            do: grant(%{"id" => "g#{n}", "approval" => "normal", "limits" => limits})

      extra = if kind == "baseline", do: %{"capacity" => [@room]}, else: %{}
      document(kind, Map.put(extra, "grants", grants))
    end

    defp fits?(asked, caps),
      do: Map.keys(asked) == Map.keys(caps) and Enum.all?(asked, fn {k, v} -> v <= caps[k] end)

    test "each hold for a create, and an owner's grant that is contained is never wider" do
      baselines = for caps <- amounts(), do: {caps, limited("baseline", [caps])}
      owners = for caps <- amounts(), do: {caps, limited("owner_grants", [caps])}

      for {most, baseline} <- baselines, {own, owner} <- owners do
        policy = compose(baseline, owner)
        [upper, lower] = policy.layers

        allowed =
          for asked <- amounts(), match?({:allow, _}, create(policy, asked)), do: asked

        assert allowed == Enum.filter(amounts(), &(fits?(&1, most) and fits?(&1, own)))

        # What the store accepts from an owner has the same names and fits below the baseline.
        contained? = Containment.excess(lower, upper) == []
        assert contained? == fits?(own, most)
        if contained?, do: assert(allowed == Enum.filter(amounts(), &fits?(&1, own)))
      end
    end

    test "do not combine out of two grants of one document" do
      halves = [%{"cpu" => 2, "memory_bytes" => 1}, %{"cpu" => 1, "memory_bytes" => 2}]
      whole = [%{"cpu" => 2, "memory_bytes" => 2}]
      both = %{"cpu" => 2, "memory_bytes" => 2}

      for {baseline, owner, layer} <- [
            {halves, whole, :baseline},
            {whole, halves, :owner_grants}
          ] do
        policy = compose(limited("baseline", baseline), limited("owner_grants", owner))
        assert {:deny, %{layer: ^layer}} = create(policy, both)
        for half <- halves, do: assert({:allow, _} = create(policy, half))
      end
    end
  end

  describe "through the gateway" do
    setup :governed_writes

    test "a write waits for a person although both documents say `normal`", %{key: key} do
      grants = [GovernedFixture.grant(%{"approval" => "normal"})]
      change = %{"grants" => grants, "revision" => System.unique_integer([:positive, :monotonic])}

      {:ok, :activated} =
        Store.activate(GovernedFixture.document("baseline", Map.put(change, "capacity", [@room])))

      change = %{change | "revision" => System.unique_integer([:positive, :monotonic])}

      {:ok, :activated} =
        Store.activate_owner_grants(GovernedFixture.document("owner_grants", change), "owner")

      {:ok, %{layers: layers}} = Store.current()
      assert Grant.approval(Enum.flat_map(layers, & &1.grants)) == :normal

      id = submitted(key)
      assert Repo.get!(Execution, id).current_state == "awaiting_approval"
      assert entries("approval_decided") == [] and entries("capability_intent") == []
      refute_received {:called, _, _}

      approve(key, id)
      assert ended(id) == "succeeded"
      assert_received {:called, _, _}
      assert [%{"decision" => "approve"}] = entries("approval_decided")
    end
  end
end
