defmodule ExOS.NormalFixtures do
  @moduledoc "Approved normals as an owner would set them."

  alias ExOS.{GatewayFixtures, Normals}
  alias ExOS.Journal.Writer

  @owner %{gateway: "macus", principal: "owner:me"}

  def owner, do: @owner

  @doc "For whom and where a normal holds."
  def key(changes \\ %{}) do
    Map.merge(
      %{
        "gateway" => "macus",
        "principal" => "agent:build",
        "target" => GatewayFixtures.host_id(),
        "namespace" => "web",
        "operation" => "incus_instance_create"
      },
      changes
    )
  end

  @doc "Limits for an instance with this many CPUs."
  def limits(cpu \\ 2) do
    %{
      "instance" => %{
        "images" => [%{"remote" => "local", "fingerprint" => String.duplicate("a", 64)}],
        "instance_types" => ["container"],
        "profiles" => ["default"],
        "networks" => ["incusbr0"],
        "config_keys" => ["limits.cpu", "limits.memory"],
        "device_types" => ["disk", "nic"],
        "limits" => %{
          "cpu" => cpu,
          "memory_bytes" => 1_073_741_824,
          "disk_bytes" => 2_147_483_648
        }
      },
      "namespace_total" => %{
        "instances" => 4,
        "cpu" => 8,
        "memory_bytes" => 4_294_967_296,
        "disk_bytes" => 8_589_934_592
      }
    }
  end

  @doc "Sets a normal over the revision `base`, in a write of its own."
  def set(key, base, limits \\ limits(), change \\ %{}),
    do: Writer.run(fn -> Normals.set(key, limits, [], change(base, change)) end)

  def withdraw(key, base, change \\ %{}),
    do: Writer.run(fn -> Normals.withdraw(key, change(base, change)) end)

  def change(base, more \\ %{}) do
    now = System.os_time(:millisecond)
    Map.merge(%{by: @owner, base_revision: base, now: now}, more)
  end
end
