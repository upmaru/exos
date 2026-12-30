defmodule ExOS.PolicyFixtures do
  @moduledoc "Policy documents, plan requests and approvals for tests."

  alias ExOS.Policy
  alias ExOS.Policy.{Approval, Document, Request}

  @target "exos-vz-1"
  @fingerprint String.duplicate("a1", 32)
  @digest "sha256:" <> String.duplicate("0", 64)

  def target, do: @target
  def fingerprint, do: @fingerprint

  @doc "A grant for creating one kind of container in the `agents` project."
  def grant(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "agents-create",
        "principals" => ["agent:claude"],
        "targets" => [@target],
        "operations" => ["incus_instance_create"],
        "namespaces" => ["agents"],
        "images" => [@fingerprint],
        "image_remotes" => ["images"],
        "profiles" => ["default"],
        "networks" => ["agents0"],
        "instance_types" => ["container"],
        "config_keys" => ["limits.cpu", "limits.memory"],
        "device_types" => ["disk", "nic"],
        "host_paths" => [],
        "limits" => %{"cpu" => 4, "memory_bytes" => 8_589_934_592},
        "approval" => "restricted"
      },
      overrides
    )
  end

  @doc "`grant/1` of a baseline that lets the owner name agents of the gateway `macus`."
  def open_grant(overrides \\ %{}) do
    new = [%{"gateway" => "macus", "prefix" => "agent:"}]
    grant(Map.merge(%{"principals" => [], "new_principals" => new}, overrides))
  end

  @doc "A document of `kind` as decoded JSON."
  def fields(kind, overrides \\ %{}) do
    %{
      "format" => "exos-policy/1",
      "kind" => kind,
      "issuer" => "macus",
      "target" => @target,
      "revision" => 1,
      "grants" => [grant()],
      "approvers" => [
        %{
          "principals" => ["owner"],
          "targets" => [@target],
          "operations" => ["incus_instance_create"],
          "namespaces" => ["agents"]
        }
      ],
      "operator_readers" => [%{"principals" => ["owner"], "targets" => [@target]}]
    }
    |> Map.merge(kind_fields(kind))
    |> Map.merge(overrides)
  end

  defp kind_fields("baseline"), do: %{"owners" => ["owner"]}
  defp kind_fields("owner_grants"), do: %{"issuer" => "owner"}

  defp kind_fields("central"),
    do: %{"issuer" => "opsmaru", "generation" => 3, "expires_at" => 2_000_000_000_000}

  defp kind_fields("standalone"), do: %{"issuer" => "operator"}

  def document(kind, overrides \\ %{}) do
    {:ok, document} = kind |> fields(overrides) |> Jason.encode!() |> Document.parse()
    document
  end

  @doc "The policy of a mode, with overrides per document kind."
  def policy(mode, overrides \\ %{}) do
    documents =
      for kind <- Policy.kinds(mode) do
        document(Atom.to_string(kind), Map.get(overrides, kind, %{}))
      end

    {:ok, policy} = Policy.compose(mode, "installation-1", documents)
    policy
  end

  @doc "A create that `grant/1` covers in full."
  def plan(overrides \\ %{}) do
    struct!(
      %Request{
        gateway: "macus",
        principal: "agent:claude",
        scopes: ["incus.read", "incus.write"],
        required_scopes: ["incus.write"],
        target: @target,
        operation: "incus_instance_create",
        plan_digest: @digest,
        namespace: "agents",
        image: %{remote: "images", fingerprint: @fingerprint},
        instance_type: "container",
        profiles: ["default"],
        networks: ["agents0"],
        config: [
          %{key: "limits.cpu", restricted: false},
          %{key: "limits.memory", restricted: false}
        ],
        devices: [
          %{type: "disk", host_path: nil, restricted: false},
          %{type: "nic", host_path: nil, restricted: false}
        ],
        limits: %{"cpu" => 2, "memory_bytes" => 4_294_967_296}
      },
      overrides
    )
  end

  @doc "The owner's approval of `plan/1` under `policy/2`."
  def approval(overrides \\ %{}) do
    struct!(
      %Approval{
        approver: "owner",
        principal: "agent:claude",
        target: @target,
        generation: nil,
        operation: "incus_instance_create",
        plan_digest: @digest,
        installation: "installation-1",
        expires_at: 1_800_000_300_000
      },
      overrides
    )
  end
end
