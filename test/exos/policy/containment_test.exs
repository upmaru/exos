defmodule ExOS.Policy.ContainmentTest do
  use ExUnit.Case, async: true

  import ExOS.PolicyFixtures

  alias ExOS.Policy.Containment

  @room %{
    "target" => "exos-vz-1",
    "memory_bytes" => 3_221_225_472,
    "disk_bytes" => 53_687_091_200,
    "keep_free_memory_bytes" => 1_073_741_824,
    "keep_free_disk_bytes" => 5_368_709_120
  }

  # What the owner's one grant has beyond these grants of the baseline.
  defp excess(owner, baseline) do
    grants =
      for {change, n} <- Enum.with_index(baseline), do: grant(Map.put(change, "id", "b#{n}"))

    baseline = document("baseline", %{"grants" => grants, "capacity" => [@room]})

    case Containment.excess(document("owner_grants", %{"grants" => [grant(owner)]}), baseline) do
      [] -> []
      [%{entry: "grants/agents-create", fields: fields}] -> fields
    end
  end

  defp says(value, change \\ %{}), do: Map.put(change, "approval", value)

  test "an owner grant fits inside the same value, and `always` inside each" do
    for {owner, inside} <- [
          {"always", ~w(always normal restricted)},
          {"normal", ~w(normal)},
          {"restricted", ~w(restricted)}
        ],
        baseline <- ~w(always normal restricted) do
      expected = if baseline in inside, do: [], else: [:approval]
      assert excess(says(owner), [says(baseline)]) == expected, "#{owner} in #{baseline}"
    end
  end

  test "`normal` is refused if any baseline grant that contains it asks a person" do
    for other <- ~w(always restricted) do
      for baseline <- [[says("normal"), says(other)], [says(other), says("normal")]] do
        assert excess(says("normal"), baseline) == [:approval]
        assert excess(says("always"), baseline) == []
      end
    end

    assert excess(says("normal"), [says("normal"), says("normal")]) == []
  end

  test "`normal` is fine beside a baseline grant that does not contain it" do
    for change <- [
          %{"namespaces" => ["builds"]},
          %{"operations" => ["incus_instance_get"]},
          %{"limits" => %{"cpu" => 1, "memory_bytes" => 1}},
          %{"limits" => %{"cpu" => 4}}
        ] do
      baseline = [says("always", change), says("normal")]
      assert excess(says("normal"), baseline) == [], inspect(change)
      assert excess(says("normal"), Enum.reverse(baseline)) == []
    end
  end

  test "`normal` does not hide what else is beyond the baseline" do
    wide = says("normal", %{"namespaces" => ["agents", "builds"]})
    assert excess(wide, [says("normal")]) == [:namespaces]

    for asks <- ~w(always restricted),
        do: assert(Enum.sort(excess(wide, [says(asks)])) == [:approval, :namespaces])
  end

  test "the owner can turn it on in one project and keep asking in another" do
    baseline =
      document("baseline", %{
        "grants" => [grant(says("normal", %{"namespaces" => ["api", "web"]}))],
        "capacity" => [@room]
      })

    grants = [
      grant(says("normal", %{"id" => "web", "namespaces" => ["web"]})),
      grant(says("always", %{"id" => "api", "namespaces" => ["api"]}))
    ]

    owner = document("owner_grants", %{"grants" => grants, "approvers" => []})
    assert Containment.excess(owner, baseline) == []
  end

  test "the disk is a limit like the others" do
    caps = &%{"limits" => %{"cpu" => 4, "disk_bytes" => &1}}
    baseline = [caps.(10)]
    assert excess(caps.(10), baseline) == []
    assert excess(caps.(11), baseline) == [:limits]
    assert excess(%{"limits" => %{"cpu" => 4}}, baseline) == [:limits]
    assert excess(caps.(1), [%{"limits" => %{"cpu" => 4}}]) == [:limits]
  end
end
