defmodule ExOS.Incus.PreviewTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  import ExUnit.CaptureLog
  alias ExOS.Incus.ScriptedIncus, as: Incus

  # A value that the approver must not see.
  @secret "marked-secret"

  # Written out, so that a change of the provider's list or of what `opsmaru_incus`
  # calls restricted fails here.
  @shown_config ~w(boot.autostart image.os limits.cpu security.nesting)
  @hidden_config ~w(cloud-init.user-data environment.DB_PASSWORD user.token nvidia.runtime
                    oci.entrypoint limit limits securityx.key new.key)
  @shown_options ~w(name path pool size readonly network nictype parent hwaddr ipv4.address
                    ipv6.address listen connect)
  @hidden_options ~w(environment.key vlan new.option)

  @restricted_shown ~w(security.idmap.size security.privileged security.syscalls.intercept.mount)
  @restricted_hidden ~w(linux.kernel_modules raw.apparmor raw.idmap raw.lxc raw.qemu
                        volatile.eth0.hwaddr)

  @nic %{"type" => "nic", "network" => "agents0"}
  @disk %{"type" => "disk", "pool" => "default", "path" => "/data"}

  defp values(shown, hidden \\ []),
    do: Map.merge(Map.new(shown, &{&1, "ok-" <> &1}), Map.new(hidden, &{&1, @secret}))

  # The settings are the instance's own, or those of its profile.
  defp preview(changes, layer \\ :own, incus \\ Incus.start()) do
    assert {200, _, answer} = answer(changes, layer, incus)
    assert Incus.writes(incus) == []
    answer["preview"]
  end

  defp answer(changes, :own, incus),
    do: incus |> provider() |> plan(input(Map.merge(%{"config" => %{}}, changes)))

  defp answer(changes, :profile, incus) do
    profile = Map.merge(%{"config" => %{}, "devices" => %{}}, changes)
    Incus.change(incus, [:profiles, "default"], profile)
    incus |> provider() |> plan(input(%{"config" => %{}}))
  end

  defp marks?(value), do: inspect(value, limit: :infinity, printable_limit: :infinity) =~ @secret

  test "the approver sees the instance as Incus would get it" do
    assert preview(%{"config" => %{"limits.cpu" => "2"}}) == %{
             "project" => "agents",
             "name" => "web",
             "type" => "container",
             "start" => true,
             "description" => "",
             "ephemeral" => false,
             "image" => %{"remote" => "local", "fingerprint" => Incus.image()},
             "profiles" => ["default"],
             "networks" => ["agents0"],
             "config" => %{"limits.cpu" => "2", "limits.memory" => "1GiB"},
             "devices" => %{
               "root" => %{
                 "type" => "disk",
                 "path" => "/",
                 "pool" => "default",
                 "size" => "10GiB"
               },
               "eth0" => @nic
             },
             "restricted" => %{"config" => [], "devices" => []},
             "omitted" => %{"config" => [], "devices" => %{}}
           }
  end

  test "it has exactly the settings of the create that follows" do
    incus = Incus.start()

    Incus.change(incus, [:profiles, "second"], %{
      "config" => %{"limits.memory" => "2GiB", "limits.cpu" => "1", "boot.autostart" => "true"},
      "devices" => %{
        "eth0" => %{"type" => "nic", "network" => "agents1", "hwaddr" => ""},
        "data" => Map.put(@disk, "size", "1GiB")
      }
    })

    input =
      input(%{
        "profiles" => ["default", "second"],
        # An empty value overrides nothing, and a device replaces another one whole.
        "config" => %{"limits.cpu" => "4", "limits.memory" => ""},
        "devices" => %{"data" => @disk},
        "description" => "Nightly build",
        "ephemeral" => true
      })

    provider = provider(incus)
    assert {200, _, %{"preview" => preview}} = plan(provider, input)
    assert preview["omitted"] == %{"config" => [], "devices" => %{}}
    assert preview["profiles"] == ["default", "second"]
    assert {200, _, _} = submit(provider, admitted(provider, input))
    assert [{"POST", "/1.0/instances", _, body}] = Incus.writes(incus)
    same = ~w(name type start description ephemeral config devices)
    assert Map.take(preview, same) == Map.take(body, same)
    assert {preview["description"], preview["ephemeral"]} == {"Nightly build", true}

    assert body["config"] ==
             %{"limits.cpu" => "4", "limits.memory" => "2GiB", "boot.autostart" => "true"}

    assert body["devices"]["data"] == @disk
    assert body["devices"]["eth0"] == %{"type" => "nic", "network" => "agents1"}
  end

  for layer <- [:own, :profile] do
    test "only listed values are shown (#{layer})" do
      preview =
        preview(
          %{
            "config" => values(@shown_config, @hidden_config),
            "devices" => %{
              "data" => Map.put(values(@shown_options, @hidden_options), "type", "nic")
            }
          },
          unquote(layer)
        )

      assert Map.take(preview["config"], @shown_config) == values(@shown_config)
      assert Map.keys(preview["config"]) -- ["limits.memory" | @shown_config] == []
      assert preview["devices"]["data"] == Map.put(values(@shown_options), "type", "nic")

      assert preview["omitted"] == %{
               "config" => Enum.sort(@hidden_config),
               "devices" => %{"data" => Enum.sort(@hidden_options)}
             }

      refute marks?(preview)
    end

    test "every restricted config key is marked, whether its value is shown or not (#{layer})" do
      config = values(@restricted_shown, @restricted_hidden)
      preview = preview(%{"config" => config}, unquote(layer))
      all = Enum.sort(@restricted_shown ++ @restricted_hidden)
      assert preview["restricted"] == %{"config" => all, "devices" => []}
      assert Map.take(preview["config"], @restricted_shown) == values(@restricted_shown)
      assert preview["omitted"]["config"] == Enum.sort(@restricted_hidden)
      refute marks?(preview)
    end

    test "every restricted device is marked, with its path on the host (#{layer})" do
      devices = %{
        "directory" => %{"type" => "disk", "source" => "/srv/data", "path" => "/data"},
        "in-pool" => Map.put(@disk, "source", "/srv/pool"),
        "char" => %{"type" => "unix-char", "source" => "/dev/kvm", "path" => "/dev/x"},
        "block" => %{"type" => "unix-block", "path" => "/dev/sda"},
        "listener" => %{
          "type" => "proxy",
          "listen" => "unix:/run/host.sock",
          "connect" => "tcp:127.0.0.1:80"
        },
        "gpu" => %{"type" => "gpu"},
        "bridged" => %{"type" => "nic", "nictype" => "bridged", "parent" => "br0"},
        "unknown" => %{"type" => "later", "new.option" => @secret},
        "volume" => Map.put(@disk, "source", @secret),
        "remote" => %{"type" => "disk", "source" => "ceph:" <> @secret, "path" => "/ceph"},
        "nic" => @nic
      }

      preview = preview(%{"devices" => devices}, unquote(layer))

      assert preview["restricted"]["devices"] ==
               ~w(block bridged char directory gpu in-pool listener remote unknown)

      hidden = %{"unknown" => "new.option", "volume" => "source", "remote" => "source"}
      assert preview["omitted"]["devices"] == Map.new(hidden, fn {name, key} -> {name, [key]} end)

      for {name, options} <- devices,
          do: assert(preview["devices"][name] == Map.delete(options, hidden[name]))

      assert "br0" in preview["networks"]
      refute marks?(preview)
    end
  end

  test "a hidden value changes the digest and not the preview" do
    incus = Incus.start()

    [one, other] =
      for value <- ["first", "second"] do
        assert {200, _, answer} =
                 answer(%{"config" => %{"environment.DB_PASSWORD" => value}}, :own, incus)

        answer
      end

    assert one["preview"] == other["preview"]
    assert one["digest"] != other["digest"]
  end

  test "planning leaves nothing in the log" do
    log =
      capture_log(fn ->
        for layer <- [:own, :profile] do
          assert preview(%{"config" => %{"environment.DB_PASSWORD" => @secret}}, layer)

          assert {422, _, _} =
                   answer(
                     %{"config" => %{"user.a" => @secret}, "image" => %{"alias" => "gone"}},
                     :own,
                     Incus.start()
                   )
        end
      end)

    refute log =~ @secret
  end
end
