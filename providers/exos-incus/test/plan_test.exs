defmodule ExOS.Incus.PlanTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  alias ExOS.Incus.ScriptedIncus, as: Incus

  test "a plan resolves what Incus would, says what it touches and changes nothing" do
    incus = Incus.start()
    assert {200, _, answer} = plan(provider(incus))

    assert %{
             "project" => "agents",
             "name" => "web",
             "image" => %{"remote" => "local", "fingerprint" => fingerprint},
             "profiles" => [%{"name" => "default", "config" => %{"limits.memory" => "1GiB"}}],
             "start" => true
           } = answer["plan"]

    assert fingerprint == Incus.image()

    # The terms of a deployment policy.
    assert answer["effects"] == %{
             "project" => "agents",
             "image" => %{"remote" => "local", "fingerprint" => fingerprint},
             "instance_type" => "container",
             "profiles" => ["default"],
             "networks" => ["agents0"],
             "config" => [
               %{"key" => "limits.cpu", "restricted" => false},
               %{"key" => "limits.memory", "restricted" => false}
             ],
             "devices" => [
               %{"name" => "eth0", "type" => "nic", "host_path" => nil, "restricted" => false},
               %{"name" => "root", "type" => "disk", "host_path" => nil, "restricted" => false}
             ],
             "limits" => %{"cpu" => 2, "memory_bytes" => 1_073_741_824}
           }

    assert Incus.writes(incus) == []
  end

  test "Incus gets exactly the approved plan, whatever changed since" do
    incus = Incus.start()
    provider = provider(incus)
    admitted = admitted(provider)

    Incus.change(incus, [:aliases, "web"], Incus.other_image())
    Incus.change(incus, [:profiles, "default", "config"], %{"security.privileged" => "true"})

    assert {200, _, %{"receipt" => %{"stage" => "accepted"}}} = submit(provider, admitted)

    assert [{"POST", "/1.0/instances", %{"project" => "agents"}, body}] = Incus.writes(incus)
    assert body["name"] == "web"
    assert body["start"] == true
    assert body["profiles"] == []
    assert %{"type" => "image", "fingerprint" => fingerprint} = body["source"]
    assert fingerprint == Incus.image()
    assert body["config"] == %{"limits.cpu" => "2", "limits.memory" => "1GiB"}
    assert Map.keys(body["devices"]) == ["eth0", "root"]
  end

  for {name, changes, kind} <- [
        {"an unknown alias", %{"image" => %{"alias" => "gone"}}, "native"},
        {"an image remote", %{"image" => %{"alias" => "debian/12", "remote" => "images"}},
         "image_remote_unavailable"},
        {"an unknown profile", %{"profiles" => ["gone"]}, "native"}
      ] do
    test "#{name} cannot be planned" do
      incus = Incus.start()
      changes = unquote(Macro.escape(changes))
      assert {422, _, %{"error" => error}} = plan(provider(incus), input(changes))
      assert %{"kind" => "plan_refused", "refusal" => %{"kind" => unquote(kind)}} = error
      assert Incus.writes(incus) == []
    end
  end
end
