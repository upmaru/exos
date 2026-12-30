defmodule ExOS.PolicyTest do
  use ExUnit.Case, async: true

  import ExOS.PolicyFixtures

  alias ExOS.Policy
  alias ExOS.Policy.Request

  @now 1_800_000_000_000
  @privileged [%{key: "security.privileged", restricted: true}]

  defp decide(policy, plan, approval \\ nil), do: Policy.evaluate(policy, plan, approval, @now)

  defp grants(overrides), do: %{"grants" => [grant(overrides)]}

  # Standalone policy that grants `security.privileged`, which needs an approval.
  defp privileged(mode \\ :standalone) do
    granted = grants(%{"config_keys" => ["security.privileged"]})
    policy(mode, Map.new(Policy.kinds(mode), &{&1, granted}))
  end

  describe "baseline mode" do
    test "a request inside both the baseline and the owner grants is allowed" do
      assert {:allow, %{grants: ["agents-create"], approver: nil}} =
               decide(policy(:baseline), plan())
    end

    test "the owner narrows two baseline namespaces to one" do
      policy =
        policy(:baseline, %{
          baseline: grants(%{"namespaces" => ["agents", "builds"]}),
          owner_grants: grants(%{"namespaces" => ["builds"]})
        })

      assert {:allow, _} = decide(policy, plan(%{namespace: "builds"}))

      assert {:deny,
              %{reason: :not_granted, layer: :owner_grants, violations: [namespaces: ["agents"]]}} =
               decide(policy, plan(%{namespace: "agents"}))
    end

    test "an owner grant outside the baseline gives nothing" do
      policy =
        policy(:baseline, %{owner_grants: grants(%{"namespaces" => ["agents", "production"]})})

      assert {:deny,
              %{reason: :not_granted, layer: :baseline, violations: [namespaces: ["production"]]}} =
               decide(policy, plan(%{namespace: "production"}))

      policy =
        policy(:baseline, %{
          owner_grants: grants(%{"operations" => ["incus_instance_delete"]})
        })

      assert {:deny, %{reason: :operation_not_granted, layer: :baseline}} =
               decide(policy, plan(%{operation: "incus_instance_delete"}))
    end

    test "an approval is needed when either side asks for one" do
      for kind <- [:baseline, :owner_grants] do
        policy = policy(:baseline, %{kind => grants(%{"approval" => "always"})})
        assert {:approval_required, %{settings: []}} = decide(policy, plan())
        assert {:allow, %{approver: "owner"}} = decide(policy, plan(), approval())
      end
    end

    test "approvers and operator readers have to be named by both sides" do
      assert Policy.approver?(policy(:baseline), "owner", plan())
      assert Policy.operator_reader?(policy(:baseline), "owner", target())

      for kind <- [:baseline, :owner_grants] do
        policy =
          policy(:baseline, %{kind => %{"approvers" => [], "operator_readers" => []}})

        refute Policy.approver?(policy, "owner", plan())
        refute Policy.operator_reader?(policy, "owner", target())
      end
    end
  end

  test "who can approve, and for which namespaces, follows from every single decision" do
    :rand.seed(:exsss, {4, 5, 6})
    names = ["agents", "builds"]
    people = ["agent:claude", "deputy", "owner"]
    operations = ["incus_instance_create", "incus_instance_delete"]
    some = fn list -> Enum.filter(list, fn _ -> :rand.uniform(3) > 1 end) end

    found =
      for _ <- 1..500 do
        document = fn ->
          approvers =
            for _ <- 1..Enum.random(1..2) do
              %{
                "principals" => ["other" | some.(people)],
                "targets" => [target()],
                "operations" => ["incus_instance_list" | some.(operations)],
                "namespaces" => ["staging" | some.(names)]
              }
            end

          %{"approvers" => approvers |> Enum.uniq()}
        end

        policy = policy(:baseline, %{baseline: document.(), owner_grants: document.()})

        for person <- people do
          namespaces = Policy.approver_namespaces(policy, person, target())
          assert Policy.approver_namespaces(policy, person, "exos-vz-2") == %{}

          for operation <- operations, namespace <- names do
            # Asked by somebody who is not among them.
            request = plan(%{operation: operation, namespace: namespace, principal: "agent:pi"})
            named = namespace in Map.get(namespaces, operation, [])
            assert named == Policy.approver?(policy, person, request)
          end
        end

        request = plan(%{principal: "agent:claude"})
        others = ["deputy", "other", "owner"]
        possible = Policy.approvable?(policy, request)
        assert possible == Enum.any?(others, &Policy.approver?(policy, &1, request))
        possible
      end

    assert true in found and false in found
  end

  describe "namespaces" do
    test "are those that a decision would allow, whatever the grants" do
      :rand.seed(:exsss, {1, 2, 3})
      names = ["agents", "builds", "staging"]
      some = fn list -> Enum.filter(list, fn _ -> :rand.uniform(2) == 1 end) end

      found =
        for _ <- 1..500 do
          document = fn ->
            grants =
              for n <- 1..3 do
                grant(%{
                  "id" => "g#{n}",
                  "namespaces" => some.(names),
                  "operations" => ["incus_instance_list" | some.(["incus_instance_get"])],
                  "principals" => ["agent:pi" | some.(["agent:claude", "agent:claude-2"])],
                  "limits" => Enum.random([%{}, %{}, %{}, %{"cpu" => 1}]),
                  "approval" => Enum.random(["restricted", "restricted", "restricted", "always"])
                })
              end

            %{"grants" => grants}
          end

          policy = policy(:baseline, %{baseline: document.(), owner_grants: document.()})
          request = read()
          allowed = &match?({:allow, _}, decide(policy, %{request | namespace: &1}))
          namespaces = Policy.namespaces(policy, request, @now)
          assert namespaces == Enum.filter(names, allowed)
          namespaces
        end

      # The documents are neither all closed nor all open.
      assert [] in found and Enum.any?(found, &(length(&1) == 1)) and
               Enum.any?(found, &(length(&1) > 1))
    end

    test "need the scope, a valid policy and a request without restricted settings" do
      open = grants(%{"operations" => ["incus_instance_get"], "limits" => %{}})
      policy = policy(:standalone, %{standalone: Map.put(open, "expires_at", @now + 1)})
      assert Policy.namespaces(policy, read(), @now) == ["agents"]
      assert Policy.namespaces(policy, read(), @now + 1) == []
      assert Policy.namespaces(policy, %{read() | scopes: ["incus.write"]}, @now) == []
      restricted = [%{key: "limits.cpu", restricted: true}]
      assert Policy.namespaces(policy, %{read() | config: restricted}, @now) == []
    end

    test "that are granted for a write are those of every document, also with an approval" do
      caller = %{gateway: "macus", principal: "agent:claude", target: target()}
      write = "incus_instance_create"
      some = &%{"grants" => Enum.map(&1, fn more -> grant(more) end)}
      names = &%{"namespaces" => &1}

      documents = %{
        baseline: some.([names.(["staging", "agents", "builds"])]),
        owner_grants:
          some.([
            names.(["builds"]),
            Map.put(names.(["agents"]), "approval", "always") |> Map.put("id", "asks"),
            Map.put(names.(["staging"]), "id", "other") |> Map.put("principals", ["agent:pi"]),
            Map.put(names.(["staging"]), "id", "read")
            |> Map.put("operations", ["incus_instance_get"])
          ])
      }

      policy = policy(:baseline, documents)
      assert Policy.granted_namespaces(policy, caller, write) == ["agents", "builds"]

      # A read there without an approval is another question.
      assert Policy.namespaces(policy, plan(), @now) == ["builds"]

      for other <- [
            %{caller | principal: "agent:x"},
            %{caller | target: "elsewhere"}
          ] do
        assert Policy.granted_namespaces(policy, other, write) == []
      end

      assert Policy.granted_namespaces(policy, caller, "incus_instance_delete") == []
    end

    test "that are granted to new principals need their gateway" do
      new = [%{"gateway" => "macus", "prefix" => "agent:"}]
      baseline = %{"grants" => [grant(%{"principals" => [], "new_principals" => new})]}
      owner = grants(%{"principals" => ["agent:later"]})
      policy = policy(:baseline, %{baseline: baseline, owner_grants: owner})
      caller = %{gateway: "macus", principal: "agent:later", target: target()}
      write = "incus_instance_create"
      assert Policy.granted_namespaces(policy, caller, write) == ["agents"]
      assert Policy.granted_namespaces(policy, %{caller | gateway: "opsmaru"}, write) == []
    end

    defp read do
      plan(%{
        operation: "incus_instance_get",
        required_scopes: ["incus.read"],
        plan_digest: nil,
        namespace: "ignored",
        image: nil,
        instance_type: nil,
        profiles: [],
        networks: [],
        config: [],
        devices: [],
        limits: %{}
      })
    end
  end

  describe "a namespace is open" do
    defp open?(policy, name \\ "agents", target \\ target()),
      do: Policy.open?(policy, target, name, @now)

    test "if every document grants one principal one operation there, also with an approval" do
      assert open?(policy(:baseline))
      assert open?(policy(:baseline, %{baseline: grants(%{"approval" => "always"})}))
      refute open?(policy(:baseline), "builds")
      refute open?(policy(:baseline), "agents", "exos-vz-2")

      for kind <- [:baseline, :owner_grants],
          other <- [
            %{"namespaces" => ["builds"]},
            %{"principals" => ["agent:pi"]},
            %{"operations" => ["incus_instance_delete"]}
          ] do
        refute open?(policy(:baseline, %{kind => grants(other)}))
      end

      for kind <- [:baseline, :owner_grants],
          do: refute(open?(policy(:baseline, %{kind => %{"grants" => []}})))
    end

    test "to a new principal that the owner names, and to nobody before that" do
      baseline = %{"grants" => [open_grant()]}
      assert open?(policy(:baseline, %{baseline: baseline}))
      refute open?(policy(:baseline, %{baseline: baseline, owner_grants: %{"grants" => []}}))
      other = grants(%{"principals" => ["service:ci"]})
      refute open?(policy(:baseline, %{baseline: baseline, owner_grants: other}))
    end

    test "only if one grant of each document has both, and never two together" do
      [one, other] = ["incus_instance_list", "incus_instance_get"]
      pi = %{"principals" => ["agent:pi"], "operations" => [other]}
      apart = %{"grants" => [grant(%{"operations" => [one]}), grant(Map.put(pi, "id", "b"))]}
      # The baseline gives each of them one operation, and the owner the other one.
      crossed = grants(%{"operations" => [other]})
      refute open?(policy(:baseline, %{baseline: apart, owner_grants: crossed}))
      assert open?(policy(:baseline, %{baseline: apart, owner_grants: grants(pi)}))
      assert open?(policy(:baseline, %{baseline: grants(pi), owner_grants: apart}))
    end

    test "or not, for documents that are as large as they can be, without a pair for each" do
      names = fn prefix -> for n <- 1..256, do: "#{prefix}#{n}" end
      operations = names.("operation_")
      large = %{"principals" => names.("agent:a"), "operations" => operations}
      other = %{large | "principals" => names.("robot:b")}
      last = %{"principals" => ["agent:a256"], "operations" => ["operation_256"]}
      many = for n <- 1..12, do: grant(Map.put(other, "id", "g#{n}"))
      new = %{"new_principals" => [%{"gateway" => "macus", "prefix" => "agent:"}]}
      baseline = &policy(:baseline, %{baseline: %{"grants" => &1}, owner_grants: &2})

      for {policy, expected} <- [
            {baseline.([grant(large)], grants(last)), true},
            {baseline.([grant(large)], grants(large)), true},
            {baseline.([grant(large)], grants(other)), false},
            {baseline.(many, %{"grants" => many}), true},
            {baseline.(many, grants(large)), false},
            {baseline.([grant(Map.merge(other, new))], grants(large)), true},
            {baseline.([], %{"grants" => many}), false},
            {baseline.(many, %{"grants" => []}), false}
          ] do
        # One pair for each principal and operation would be 65,536 for each grant.
        {:reductions, before} = Process.info(self(), :reductions)
        assert open?(policy) == expected
        {:reductions, later} = Process.info(self(), :reductions)
        assert later - before < 500_000
      end
    end

    test "only while the policy is valid, which is checked before any grant" do
      policy = policy(:enrolled)
      # It would fail on these.
      broken = %{policy | layers: for(layer <- policy.layers, do: %{layer | grants: :broken})}
      refute Policy.open?(broken, target(), "agents", 2_000_000_000_000)
      assert open?(policy)
      refute Policy.open?(policy, target(), "agents", 2_000_000_000_000)
    end
  end

  test "a caller is named if every document grants it one same operation" do
    caller = %{gateway: "macus", principal: "agent:claude", target: target()}
    [list, get] = ["incus_instance_list", "incus_instance_get"]
    some = &%{"grants" => Enum.map(&1, fn more -> grant(more) end)}

    for {baseline, owner, named} <- [
          {[%{"operations" => [list, get]}], [%{"operations" => [get]}], true},
          {[%{"operations" => [list]}], [%{"operations" => [get]}], false},
          {[%{"operations" => [get]}], [], false},
          {[%{"operations" => [get], "principals" => ["agent:pi"]}], [%{"operations" => [get]}],
           false}
        ] do
      documents = %{baseline: some.(baseline), owner_grants: some.(owner)}
      assert Policy.named?(policy(:baseline, documents), caller) == named
    end

    policy = policy(:standalone)
    assert Policy.named?(policy, caller)
    refute Policy.named?(policy, %{caller | principal: "agent:pi"})
    refute Policy.named?(policy, %{caller | target: "exos-vz-2"})
  end

  describe "new principals of a baseline" do
    defp opened(principals, overrides \\ %{}) do
      policy(:baseline, %{
        baseline: %{"grants" => [open_grant(overrides)]},
        owner_grants: grants(%{"principals" => principals})
      })
    end

    defp listed?(policy, plan), do: Policy.listed?(policy, plan, plan.operation)

    test "can do what both documents allow once the owner names them" do
      policy = opened(["agent:new"])
      new = plan(%{principal: "agent:new"})
      assert {:allow, %{approver: nil}} = decide(policy, new)
      assert listed?(policy, new)

      assert {:deny, %{layer: :baseline, violations: [namespaces: ["builds"]]}} =
               decide(policy, %{new | namespace: "builds"})

      asked = opened(["agent:new"], %{"approval" => "always"})
      assert {:approval_required, _} = decide(asked, new)
      assert {:allow, _} = decide(asked, new, approval(%{principal: "agent:new"}))
    end

    test "get nothing from the baseline alone" do
      policy = opened(["agent:new"])

      for name <- ["agent:other", "agent:newer", "agent:", "agent:ne"] do
        other = plan(%{principal: name})
        assert {:deny, %{reason: :operation_not_granted}} = decide(policy, other)
        refute listed?(policy, other)
      end
    end

    test "count only behind the gateway that the baseline names" do
      policy = opened(["agent:new"])
      elsewhere = plan(%{principal: "agent:new", gateway: "opsmaru"})

      assert {:deny, %{reason: :operation_not_granted, layer: :baseline}} =
               decide(policy, elsewhere)

      refute listed?(policy, elsewhere)
    end

    test "never include one that has another prefix or is only the prefix" do
      for name <- ["agent:", "agents:new", "xagent:new", "Agent:new"] do
        policy = opened([name])
        assert {:deny, %{layer: :baseline}} = decide(policy, plan(%{principal: name}))
        refute listed?(policy, plan(%{principal: name}))
      end
    end

    test "do not change documents without the field, which look at no gateway" do
      for mode <- [:baseline, :enrolled, :standalone], gateway <- ["macus", "opsmaru"] do
        assert {:allow, _} = decide(policy(mode), plan(%{gateway: gateway}))
        assert listed?(policy(mode), plan(%{gateway: gateway}))
        other = plan(%{gateway: gateway, principal: "agent:other"})
        assert {:deny, %{reason: :operation_not_granted}} = decide(policy(mode), other)
      end

      # The same holds for a name that a grant lists next to the field.
      policy = opened(["agent:claude"], %{"principals" => ["agent:claude"]})
      assert {:allow, _} = decide(policy, plan(%{gateway: "opsmaru"}))
    end
  end

  describe "allowlist" do
    test "an unlisted config key is denied by name" do
      nesting = %{key: "security.nesting", restricted: false}

      assert {:deny, %{reason: :not_granted, violations: [config_keys: ["security.nesting"]]}} =
               decide(policy(:enrolled), plan(%{config: [nesting]}))
    end

    test "every dimension denies what the grant does not list" do
      disk = %{type: "disk", host_path: nil, restricted: false}
      image = plan().image

      for {change, violation} <- [
            {%{namespace: "other"}, {:namespaces, ["other"]}},
            {%{image: %{image | fingerprint: "b2"}}, {:images, ["b2"]}},
            {%{image: %{image | remote: "local"}}, {:image_remotes, ["local"]}},
            {%{image: %{fingerprint: fingerprint()}}, {:image_remotes, [nil]}},
            {%{instance_type: "virtual-machine"}, {:instance_types, ["virtual-machine"]}},
            {%{profiles: ["default", "gpu"]}, {:profiles, ["gpu"]}},
            {%{networks: ["lan"]}, {:networks, ["lan"]}},
            {%{devices: [%{disk | type: "gpu"}]}, {:device_types, ["gpu"]}},
            {%{devices: [%{disk | host_path: "/etc"}]}, {:host_paths, ["/etc"]}}
          ] do
        assert {:deny, %{reason: :not_granted, violations: [^violation]}} =
                 decide(policy(:standalone), plan(change), approval())
      end

      for change <- [
            %{principal: "agent:other"},
            %{target: "exos-vz-2"},
            %{operation: "incus_instance_delete"}
          ] do
        assert {:deny, %{reason: :operation_not_granted}} =
                 decide(policy(:standalone), plan(change))
      end
    end

    test "limits are caps, and an amount that is unstated, unbounded or not a count is denied" do
      policy = policy(:standalone)
      at_cap = %{"cpu" => 4, "memory_bytes" => 8_589_934_592}
      assert {:allow, _} = decide(policy, plan(%{limits: at_cap}))

      for {limits, names} <- [
            {%{at_cap | "cpu" => 5}, ["cpu"]},
            {%{at_cap | "cpu" => nil}, ["cpu"]},
            {%{at_cap | "cpu" => 0}, ["cpu"]},
            {%{at_cap | "cpu" => -1}, ["cpu"]},
            {%{at_cap | "cpu" => "2"}, ["cpu"]},
            {Map.delete(at_cap, "cpu"), ["cpu"]},
            {Map.put(at_cap, "disk_bytes", 1), ["disk_bytes"]},
            {%{}, ["cpu", "memory_bytes"]}
          ] do
        assert {:deny, %{violations: [limits: ^names]}} = decide(policy, plan(%{limits: limits}))
      end
    end

    test "two grants never combine to cover one request" do
      a = grant(%{"id" => "a", "namespaces" => ["agents"], "networks" => ["agents0"]})
      b = grant(%{"id" => "b", "namespaces" => ["builds"], "networks" => ["builds0"]})
      policy = policy(:standalone, %{standalone: %{"grants" => [a, b]}})

      assert {:allow, %{grants: ["b"]}} =
               decide(policy, plan(%{namespace: "builds", networks: ["builds0"]}))

      assert {:deny, %{reason: :not_granted}} = decide(policy, plan(%{networks: ["builds0"]}))
    end

    test "verified caller scopes bound what policy grants" do
      for mode <- [:baseline, :enrolled, :standalone] do
        assert {:deny, %{reason: :scope_missing}} =
                 decide(policy(mode), plan(%{scopes: ["incus.read"]}))

        assert {:deny, %{reason: :scope_missing}} =
                 decide(policy(mode), plan(%{required_scopes: []}))
      end
    end

    test "a policy outside its validity window decides nothing" do
      window = %{"not_before" => @now, "expires_at" => @now + 1_000}
      policy = policy(:enrolled, %{central: window})
      assert {:allow, _} = Policy.evaluate(policy, plan(), nil, @now)
      assert {:allow, _} = Policy.evaluate(policy, plan(), nil, @now + 999)

      for now <- [@now - 1, @now + 1_000] do
        assert {:deny, %{reason: :policy_not_valid, layer: :central}} =
                 Policy.evaluate(policy, plan(), nil, now)
      end
    end

    test "a request has to state every field" do
      fields = plan() |> Map.from_struct()

      for field <- Map.keys(fields) do
        assert_raise ArgumentError, fn -> struct!(Request, Map.delete(fields, field)) end
      end
    end
  end

  describe "restricted settings" do
    test "a granted restricted setting still needs an approval" do
      plan = plan(%{config: @privileged})

      assert {:approval_required, %{settings: [config_key: "security.privileged"]}} =
               decide(privileged(), plan)

      assert {:allow, %{approver: "owner"}} = decide(privileged(), plan, approval())
    end

    test "an approval cannot replace a grant" do
      assert {:deny, %{violations: [config_keys: ["security.privileged"]]}} =
               decide(policy(:standalone), plan(%{config: @privileged}), approval())
    end

    test "a listed host path counts as restricted whatever the provider says" do
      policy = policy(:standalone, %{standalone: grants(%{"host_paths" => ["/srv/cache"]})})
      disk = %{type: "disk", host_path: "/srv/cache", restricted: false}

      assert {:approval_required, %{settings: [device_type: "disk"]}} =
               decide(policy, plan(%{devices: [disk]}))

      for path <- ["/srv", "/srv/cache/deeper", "/srv/cache/../../etc"] do
        assert {:deny, %{violations: [host_paths: [^path]]}} =
                 decide(policy, plan(%{devices: [%{disk | host_path: path}]}), approval())
      end
    end

    test "an unclear classification counts as restricted" do
      item = %{key: "limits.cpu", restricted: nil}
      assert {:approval_required, _} = decide(policy(:standalone), plan(%{config: [item]}))
    end

    test "an approval counts only for the exact plan, caller, approver and time" do
      plan = plan(%{config: @privileged})

      for change <- [
            %{plan_digest: "sha256:" <> String.duplicate("1", 64)},
            %{principal: "agent:other"},
            %{target: "exos-vz-2"},
            %{operation: "incus_instance_delete"},
            %{generation: 3},
            %{expires_at: @now},
            %{approver: "stranger"}
          ] do
        assert {:approval_required, _} = decide(privileged(), plan, approval(change))
      end
    end

    test "nobody approves their own request, even when named as an approver" do
      approvers = [
        %{
          "principals" => ["agent:claude"],
          "targets" => [target()],
          "operations" => ["incus_instance_create"],
          "namespaces" => ["agents"]
        }
      ]

      policy =
        policy(:standalone, %{
          standalone: Map.put(grants(%{"approval" => "always"}), "approvers", approvers)
        })

      assert {:approval_required, _} =
               decide(policy, plan(), approval(%{approver: "agent:claude"}))
    end

    test "an approver decides only for the listed project" do
      policy = policy(:standalone)
      assert Policy.approver?(policy, "owner", plan())
      refute Policy.approver?(policy, "owner", plan(%{namespace: "builds"}))
      refute Policy.approver?(policy, "owner", plan(%{operation: "incus_instance_delete"}))
      refute Policy.approver?(policy, "owner", plan(%{target: "exos-vz-2"}))
    end

    test "a second grant without an approval does not bypass one that asks for it" do
      strict = grant(%{"id" => "strict", "approval" => "always"})
      policy = policy(:standalone, %{standalone: %{"grants" => [strict, grant()]}})
      assert {:approval_required, _} = decide(policy, plan())
    end
  end

  describe "modes" do
    test "a mode accepts only its own documents, all of them, for one target" do
      baseline = document("baseline")
      owner = document("owner_grants")
      central = document("central")
      standalone = document("standalone")

      for {mode, documents} <- [
            {:baseline, [baseline]},
            {:baseline, [owner]},
            {:baseline, [baseline, baseline]},
            {:baseline, [baseline, central]},
            {:baseline, [baseline, document("owner_grants", %{"target" => "exos-vz-2"})]},
            {:enrolled, []},
            {:enrolled, [standalone]},
            {:enrolled, [central, standalone]},
            {:standalone, [central]},
            {:standalone, [baseline, owner]}
          ] do
        assert {:error, :policy_incomplete} = Policy.compose(mode, "installation-1", documents)
      end

      assert {:ok, _} = Policy.compose(:baseline, "installation-1", [owner, baseline])
    end

    test "after a mode change neither the old policy nor an old approval authorizes anything" do
      plan = plan(%{config: @privileged})
      approval = approval(%{generation: 3})
      assert {:allow, _} = decide(privileged(:enrolled), plan, approval)

      assert {:error, :policy_incomplete} =
               Policy.compose(:standalone, "installation-2", privileged(:enrolled).layers)

      {:ok, standalone} =
        Policy.compose(:standalone, "installation-2", privileged(:standalone).layers)

      assert {:approval_required, _} = decide(standalone, plan, approval)

      # The missing generation alone is not what ended it.
      assert {:approval_required, _} = decide(standalone, plan, approval())

      # Going back to enrolled does not revive it either.
      {:ok, enrolled} =
        Policy.compose(:enrolled, "installation-3", privileged(:enrolled).layers)

      assert {:approval_required, _} = decide(enrolled, plan, approval)
    end

    test "standalone policy works from a local document alone, with no central one or expiry" do
      policy = policy(:standalone)
      assert [%{kind: :standalone, issuer: "operator", expires_at: nil}] = policy.layers
      assert is_nil(policy.generation)
      assert {:allow, _} = decide(policy, plan())
    end
  end
end
