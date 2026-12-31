defmodule ExOS.Policy.GrantTest do
  use ExUnit.Case, async: true

  import ExOS.PolicyFixtures

  alias ExOS.Policy
  alias ExOS.Policy.{Document, Grant}

  @values ~w(always normal restricted)
  @room [
    %{
      "target" => "exos-vz-1",
      "memory_bytes" => 3_221_225_472,
      "disk_bytes" => 53_687_091_200,
      "keep_free_memory_bytes" => 1_073_741_824,
      "keep_free_disk_bytes" => 5_368_709_120
    }
  ]

  defp both(baseline, owner) do
    policy(:baseline, %{
      baseline: %{"grants" => [grant(%{"approval" => baseline})], "capacity" => @room},
      owner_grants: %{"grants" => [grant(%{"approval" => owner})]}
    })
  end

  describe "the approval that counts" do
    test "is that of both documents, and a person's if they differ" do
      for baseline <- @values, owner <- @values do
        grants = Enum.flat_map(both(baseline, owner).layers, & &1.grants)
        expected = if baseline == owner, do: String.to_existing_atom(owner), else: :always
        assert Grant.approval(grants) == expected, "#{baseline} and #{owner}"
        assert Grant.approval(Enum.reverse(grants)) == expected
      end
    end

    test "is a normal's only if every grant has it, however many there are" do
      grant = fn value -> %Grant{id: "g", approval: value} end
      normal = grant.(:normal)
      assert Grant.approval([normal]) == :normal
      assert Grant.approval([normal, normal, normal]) == :normal

      for other <- [:always, :restricted],
          at <- 0..3,
          do:
            assert(
              Grant.approval(List.insert_at(List.duplicate(normal, 3), at, grant.(other))) ==
                :always
            )
    end
  end

  test "nothing passes without an approval unless both documents say `restricted`" do
    # The one that a write has, and that of a read by a provider, which has no plan.
    for request <- [plan(), plan(%{plan_digest: nil})], baseline <- @values, owner <- @values do
      decision = Policy.evaluate(both(baseline, owner), request, nil, 0)

      if baseline == "restricted" and owner == "restricted",
        do: assert({:allow, %{approver: nil}} = decision),
        else: assert({:approval_required, %{settings: []}} = decision)
    end
  end

  test "a person can approve whatever the documents say" do
    for baseline <- @values, owner <- @values do
      decision = Policy.evaluate(both(baseline, owner), plan(), approval(), 0)
      assert {:allow, _} = decision
    end
  end

  describe "the disk of one instance" do
    setup do
      caps = %{"cpu" => 4, "memory_bytes" => 8_589_934_592, "disk_bytes" => 10_737_418_240}
      grants = [grant(%{"limits" => caps})]
      %{grants: [grant]} = document("baseline", %{"grants" => grants})
      {:ok, grant: grant, amounts: %{"cpu" => 2, "memory_bytes" => 4_294_967_296}}
    end

    test "is at most the limit", %{grant: grant, amounts: amounts} do
      sized = &plan(%{limits: Map.put(amounts, "disk_bytes", &1)})
      for size <- [1, 10_737_418_240], do: assert(Grant.violations(grant, sized.(size)) == [])

      for size <- [10_737_418_241, 0, nil],
          do: assert(Grant.violations(grant, sized.(size)) == [limits: ["disk_bytes"]])
    end

    test "has to be stated", %{grant: grant, amounts: amounts} do
      assert Grant.violations(grant, plan(%{limits: amounts})) == [limits: ["disk_bytes"]]
    end

    test "needs a limit once it is stated", %{amounts: amounts} do
      %Document{grants: [grant]} = document("baseline")
      request = plan(%{limits: Map.put(amounts, "disk_bytes", 1)})
      assert Grant.violations(grant, request) == [limits: ["disk_bytes"]]
    end
  end
end
