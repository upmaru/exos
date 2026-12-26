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

    refute document("standalone", %{"grants" => [grant(%{"projects" => []})]}).digest ==
             compact.digest
  end

  test "fields a grant leaves out allow nothing" do
    bare = Map.take(grant(), ~w(id principals targets operations approval))
    {:ok, %{grants: [parsed]}} = parse(fields("standalone", %{"grants" => [bare]}))
    assert parsed.projects == [] and parsed.host_paths == [] and parsed.limits == %{}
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
      %{"approvers" => [Map.delete(approver, "projects")]},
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
      %{"projects" => ["agents", nil]},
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
