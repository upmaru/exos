defmodule ExOS.Policy.DocumentTest do
  use ExUnit.Case, async: true

  import ExOS.PolicyFixtures

  alias ExOS.Policy.Document

  @docs Path.expand("../../../docs/deployment-policy.md", __DIR__)

  defp parse(fields), do: fields |> Jason.encode!() |> Document.parse()

  test "parses every kind" do
    for {kind, atom} <- [
          {"baseline", :baseline},
          {"owner_grants", :owner_grants},
          {"central", :central},
          {"standalone", :standalone}
        ] do
      assert {:ok, %Document{kind: ^atom, revision: 1, grants: [grant]}} = parse(fields(kind))
      assert grant.config_keys == ["limits.cpu", "limits.memory"]
      assert grant.approval == :restricted
    end

    assert document("baseline").owners == ["owner"]
    assert document("central").generation == 3
  end

  test "the digest ignores layout but no content" do
    fields = fields("standalone")
    {:ok, compact} = parse(fields)
    {:ok, pretty} = fields |> Jason.encode!(pretty: true) |> Document.parse()
    assert compact == pretty
    assert "sha256:" <> <<_::binary-64>> = compact.digest

    refute document("standalone", %{"revision" => 2}).digest == compact.digest

    refute document("standalone", %{"grants" => [grant(%{"namespaces" => []})]}).digest ==
             compact.digest
  end

  test "fields a grant leaves out allow nothing" do
    bare = Map.take(grant(), ~w(id principals targets operations approval))
    {:ok, %{grants: [parsed]}} = parse(fields("standalone", %{"grants" => [bare]}))
    assert parsed.namespaces == [] and parsed.host_paths == [] and parsed.limits == %{}
  end

  test "every kind refuses `projects`, also beside `namespaces`" do
    for kind <- ~w(baseline owner_grants central standalone) do
      %{"grants" => [grant], "approvers" => [approver]} = fields(kind)

      for {field, entry} <- [{"grants", grant}, {"approvers", approver}] do
        {names, bare} = Map.pop!(entry, "namespaces")
        assert {:ok, _} = parse(fields(kind, %{field => [entry]}))

        for old <- [bare, entry], names <- [names, []] do
          entries = [Map.put(old, "projects", names)]
          assert {:error, :policy_malformed} = parse(fields(kind, %{field => entries})), kind
        end
      end
    end
  end

  test "another format version is refused as such" do
    for format <- ["exos-policy/2", "other"] do
      assert {:error, :policy_format_unsupported} =
               parse(fields("standalone", %{"format" => format}))
    end
  end

  test "refuses malformed documents" do
    standalone = fields("standalone")
    [approver] = standalone["approvers"]

    changes = [
      %{"format" => 1},
      %{"kind" => "other"},
      %{"kind" => nil},
      %{"issuer" => ""},
      %{"target" => "two words"},
      %{"revision" => 0},
      %{"revision" => "1"},
      %{"revision" => 1.0},
      %{"revision" => 9_007_199_254_740_992},
      %{"generation" => 1},
      %{"owners" => ["owner"]},
      %{"expires_at" => nil},
      %{"not_before" => nil},
      %{"not_before" => 5, "expires_at" => 5},
      %{"comment" => "unknown field"},
      %{"grants" => %{}},
      %{"grants" => [grant(), grant()]},
      %{"approvers" => [Map.delete(approver, "namespaces")]},
      %{"approvers" => [Map.put(approver, "networks", [])]},
      %{"operator_readers" => [%{"principals" => ["owner"]}]},
      %{"operator_readers" => ["owner"]}
    ]

    for change <- changes do
      assert {:error, :policy_malformed} = parse(Map.merge(standalone, change)), inspect(change)
    end

    for field <- ~w(format kind issuer target revision grants) do
      assert {:error, :policy_malformed} = parse(Map.delete(standalone, field)), field
    end

    assert {:error, :policy_malformed} = parse(Map.delete(fields("baseline"), "owners"))

    for field <- ~w(generation expires_at) do
      assert {:error, :policy_malformed} = parse(Map.delete(fields("central"), field)), field
    end
  end

  test "refuses malformed grants, wildcards included" do
    changes = [
      %{"id" => nil},
      %{"approval" => "never"},
      %{"approval" => nil},
      %{"principals" => ["*"]},
      %{"principals" => "agent:claude"},
      %{"principals" => ["agent:claude", "agent:claude"]},
      %{"operations" => ["incus_*"]},
      %{"namespaces" => ["agents", nil]},
      %{"images" => ["a1b2"]},
      %{"images" => [String.duplicate("A1", 32)]},
      %{"config_keys" => ["raw.*"]},
      %{"device_types" => ["Disk"]},
      %{"host_paths" => ["srv"]},
      %{"host_paths" => ["/"]},
      %{"host_paths" => ["/srv/"]},
      %{"host_paths" => ["/srv/../etc"]},
      %{"host_paths" => ["/srv/*"]},
      %{"host_paths" => ["/" <> String.duplicate("a", 4096)]},
      %{"limits" => %{"cpu" => 0}},
      %{"limits" => %{"cpu" => nil}},
      %{"limits" => %{"cpu" => "4"}},
      %{"limits" => []},
      %{"project" => ["agents"]}
    ]

    for change <- changes do
      assert {:error, :policy_malformed} =
               parse(fields("standalone", %{"grants" => [grant(change)]})),
             inspect(change)
    end

    for field <- ~w(id principals targets operations approval) do
      assert {:error, :policy_malformed} =
               parse(fields("standalone", %{"grants" => [Map.delete(grant(), field)]})),
             field
    end
  end

  describe "new principals" do
    defp prefixed(prefix, overrides \\ %{}) do
      new = [%{"gateway" => "macus", "prefix" => prefix}]

      parse(
        fields("baseline", Map.put(overrides, "grants", [open_grant(%{"new_principals" => new})]))
      )
    end

    test "are a gateway and a prefix in a baseline" do
      {:ok, %{grants: [grant]}} = prefixed("agent:")
      assert grant.new_principals == [%{gateway: "macus", prefix: "agent:"}]
      assert {:ok, _} = prefixed("team/a:agent:")
      assert {:ok, _} = prefixed(String.duplicate("a", 255) <> ":")
      assert [%{new_principals: []}] = document("baseline").grants
    end

    test "are refused in every other kind of document, even as an empty list" do
      for kind <- ~w(owner_grants central standalone),
          new <- [open_grant()["new_principals"], []] do
        grants = [grant(%{"new_principals" => new})]
        assert {:error, :policy_malformed} = parse(fields(kind, %{"grants" => grants})), kind
        assert {:ok, _} = parse(fields("baseline", %{"grants" => grants}))
      end
    end

    test "need a whole prefix and its gateway" do
      for prefix <-
            ["agent", "", ":", "agent:*", "*:", "agent:\n", "a b:", nil] ++
              [String.duplicate("a", 256) <> ":"] do
        assert {:error, :policy_malformed} = prefixed(prefix), inspect(prefix)
      end

      entry = %{"gateway" => "macus", "prefix" => "agent:"}

      for new <- [
            nil,
            entry,
            ["agent:"],
            [entry, entry],
            [Map.delete(entry, "gateway")],
            [Map.delete(entry, "prefix")],
            [%{entry | "gateway" => "*"}],
            [%{entry | "gateway" => nil}],
            [Map.put(entry, "target", target())],
            for(n <- 1..257, do: %{entry | "prefix" => "agent#{n}:"})
          ] do
        assert {:error, :policy_malformed} =
                 parse(
                   fields("baseline", %{"grants" => [open_grant(%{"new_principals" => new})]})
                 ),
               inspect(new)
      end
    end

    test "cannot stand for an owner, an approver, an operator reader or ExOS itself" do
      base = fields("baseline")
      [approver] = base["approvers"]
      [reader] = base["operator_readers"]

      for principal <- ["person:ann", "person:"],
          taken <- [
            %{"owners" => ["owner", principal]},
            %{"approvers" => [approver, %{approver | "principals" => ["owner", principal]}]},
            %{"operator_readers" => [%{reader | "principals" => [principal]}]}
          ] do
        assert {:error, :policy_malformed} = prefixed("person:", taken), inspect(taken)
        assert {:ok, _} = prefixed("agent:", taken)
      end

      assert {:error, :policy_malformed} = prefixed("system:")
      assert {:ok, _} = prefixed("systems:")

      # The second grant counts too.
      new = [%{"gateway" => "opsmaru", "prefix" => "system:"}]
      second = open_grant(%{"id" => "second", "new_principals" => new})

      assert {:error, :policy_malformed} =
               parse(fields("baseline", %{"grants" => [open_grant(), second]}))
    end
  end

  describe "a normal and the capacity" do
    @room %{
      "target" => "exos-vz-1",
      "memory_bytes" => 3_221_225_472,
      "disk_bytes" => 53_687_091_200,
      "keep_free_memory_bytes" => 1_073_741_824,
      "keep_free_disk_bytes" => 5_368_709_120
    }
    @elsewhere %{@room | "target" => "exos-vz-2"}

    defp normal(targets \\ ["exos-vz-1"]),
      do: grant(%{"approval" => "normal", "targets" => targets})

    defp baseline(grants, capacity),
      do: parse(fields("baseline", %{"grants" => grants, "capacity" => capacity}))

    test "are in a baseline" do
      assert {:ok, %{grants: [%{approval: :normal}], capacity: [room]}} =
               baseline([normal()], [@room])

      assert room == %{
               target: "exos-vz-1",
               memory_bytes: 3_221_225_472,
               disk_bytes: 53_687_091_200,
               keep_free_memory_bytes: 1_073_741_824,
               keep_free_disk_bytes: 5_368_709_120
             }

      # The capacity also counts for a write that a person approves.
      assert {:ok, %{capacity: [_, _]}} = baseline([grant()], [@room, @elsewhere])
    end

    test "need each other for each target of the grant" do
      both = ["exos-vz-1", "exos-vz-2"]
      without = fields("baseline", %{"grants" => [normal()]})
      assert {:error, :policy_malformed} = parse(without)

      for {grants, capacity} <- [
            {[normal()], []},
            {[normal()], [@elsewhere]},
            {[normal(both)], [@room]},
            {[normal(both)], [@elsewhere]},
            # A grant that comes later, beside one that asks.
            {[grant(), %{normal(["exos-vz-2"]) | "id" => "second"}], [@room]}
          ] do
        assert {:error, :policy_malformed} = baseline(grants, capacity)
      end

      assert {:ok, _} = baseline([normal(both)], [@room, @elsewhere])
      # One entry is enough for two grants on the same target.
      assert {:ok, _} = baseline([normal(), %{normal() | "id" => "second"}], [@room])
      # A target of a grant that always asks needs none.
      asks = grant(%{"id" => "second", "targets" => ["exos-vz-2"], "approval" => "always"})
      assert {:ok, _} = baseline([normal(), asks], [@room])
    end

    test "are refused in the other modes, and only the normal is for an owner" do
      for kind <- ~w(central standalone) do
        assert {:error, :policy_malformed} = parse(fields(kind, %{"grants" => [normal()]})), kind
      end

      assert {:ok, %{grants: [%{approval: :normal}], capacity: []}} =
               parse(fields("owner_grants", %{"grants" => [normal()]}))

      for kind <- ~w(owner_grants central standalone), capacity <- [[@room], []] do
        assert {:error, :policy_malformed} = parse(fields(kind, %{"capacity" => capacity})), kind
      end
    end

    test "have one whole entry for each target" do
      amounts = Map.keys(@room) -- ["target"]

      changed =
        for name <- amounts, value <- [0, -1, 1.5, "1", nil, 9_007_199_254_740_992] do
          [%{@room | name => value}]
        end

      missing = for name <- Map.keys(@room), do: [Map.delete(@room, name)]

      other = [
        nil,
        @room,
        ["exos-vz-1"],
        [Map.put(@room, "cpu", 4)],
        [%{@room | "target" => "*"}],
        [@room, @room],
        [@room, %{@room | "memory_bytes" => 1}],
        for(n <- 1..257, do: %{@room | "target" => "t#{n}"})
      ]

      for capacity <- changed ++ missing ++ other do
        assert {:error, :policy_malformed} = baseline([grant()], capacity), inspect(capacity)
      end
    end

    test "change nothing about a document without them" do
      json =
        ~s({"format": "exos-policy/1", "kind": "baseline", "issuer": "macus", "target": "exos-vz-1", "revision": 4, "owners": ["owner"], "grants": [{"id": "a", "principals": ["agent:claude"], "targets": ["exos-vz-1"], "operations": ["incus_instance_create"], "approval": "always"}]})

      assert {:ok, %{capacity: [], grants: [%{approval: :always}]} = document} =
               Document.parse(json)

      assert document.digest ==
               "sha256:8830d8e253fddc7faa556cf448da57f6c573fc924705feadecfa211a8d32095b"
    end
  end

  test "refuses input that is not one bounded JSON object" do
    for json <- ["", "{", "[]", "null", <<255>>, nil] do
      assert {:error, :policy_malformed} = Document.parse(json)
    end

    json = Jason.encode!(fields("standalone"))
    assert {:ok, _} = Document.parse(json <> String.duplicate(" ", 262_144 - byte_size(json)))

    assert {:error, :policy_malformed} =
             Document.parse(json <> String.duplicate(" ", 262_145 - byte_size(json)))

    many = for n <- 1..257, do: grant(%{"id" => "g#{n}"})
    assert {:ok, _} = parse(fields("standalone", %{"grants" => tl(many)}))
    assert {:error, :policy_malformed} = parse(fields("standalone", %{"grants" => many}))
  end

  test "refuses a repeated key instead of keeping the last one" do
    json = Jason.encode!(fields("standalone"))
    repeated = String.replace(json, ~s("revision":1), ~s("revision":9,"revision":1))
    assert repeated != json
    assert {:error, :policy_malformed} = Document.parse(repeated)

    nested = String.replace(json, ~s("cpu":4), ~s("cpu":400,"cpu":4))
    assert nested != json
    assert {:error, :policy_malformed} = Document.parse(nested)
  end

  test "the documented examples are valid" do
    examples = Regex.scan(~r/```json\n(.*?)```/s, File.read!(@docs), capture: :all_but_first)
    assert [baseline, owner, central, standalone] = List.flatten(examples)
    assert {:ok, %{kind: :baseline}} = Document.parse(baseline)
    assert {:ok, %{kind: :owner_grants}} = Document.parse(owner)
    assert {:ok, %{kind: :central}} = Document.parse(central)
    assert {:ok, %{kind: :standalone}} = Document.parse(standalone)
  end
end
