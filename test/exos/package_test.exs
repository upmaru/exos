defmodule ExOS.PackageTest do
  use ExOS.DataCase

  alias ExOS.{CanonicalJSON, Dispatcher, Package}
  alias ExOS.Capability.Registry
  alias ExOS.Package.{Metadata, Plan, Search}

  @operations [Search, Metadata, Plan]
  @caller %{
    gateway: "local",
    target: "vm",
    principal: "agent",
    scopes: ~w(package.search package.metadata package.plan)
  }
  @key {"vm", "dev"}
  @pin %{"rev" => String.duplicate("a", 40), "narHash" => "sha256-" <> Base.encode64(<<0::256>>)}
  @index Map.merge(@pin, %{
           "system" => "aarch64-linux",
           "packages" => %{
             "git" => %{"version" => "2.54.0", "description" => "Distributed version control"},
             "jq" => %{"version" => "1.8.2", "description" => "JSON processor"}
           }
         })
  @snapshot %{
    system: "aarch64-linux",
    generation: "7",
    installed: ["jq"],
    pin: @pin,
    index: CanonicalJSON.encode!(@index)
  }
  @input %{"profile" => "dev", "name" => "git", "revision" => @pin["rev"]}

  setup do
    previous =
      for module <- [Dispatcher, Package], do: {module, Application.fetch_env(:exos, module)}

    on_exit(fn ->
      for module <- @operations, do: Registry.withdraw(module.descriptor().operation_id)

      for {module, value} <- previous do
        case value do
          {:ok, env} -> Application.put_env(:exos, module, env)
          :error -> Application.delete_env(:exos, module)
        end
      end
    end)

    grants =
      Map.new(@operations, fn module ->
        :ok = Registry.register(module)
        descriptor = module.descriptor()
        grant = %{permissions: descriptor.permissions, resources: %{"profile" => "dev"}}
        {{"local", "agent", "vm", descriptor.operation_id, "1"}, [grant]}
      end)

    Application.put_env(:exos, Dispatcher, grants)
    configure(@snapshot)
  end

  test "discovery, pinned metadata and repeatable plans use the same profile without activation" do
    assert {:ok, %{result: %{"names" => ["git", "jq"]}}} = search("")
    assert {:ok, %{result: %{"names" => ["git"], "revision" => revision}}} = search("GI")
    assert revision == @input["revision"]
    assert {:ok, %{result: metadata}} = dispatch("metadata", @input)
    assert metadata["description"] == "Distributed version control"
    assert {:ok, %{result: plan}} = dispatch("plan", @input)
    assert {:ok, %{result: ^plan}} = dispatch("plan", @input)
    assert plan["version"] == metadata["version"]
    assert plan["nar_hash"] == @pin["narHash"]
    assert plan["revision"] == revision

    assert %{
             "profile" => "dev",
             "target" => "vm",
             "system" => "aarch64-linux",
             "base_generation" => "7",
             "name" => "git",
             "change" => "install",
             "approval_required" => true
           } = plan

    assert byte_size(plan["plan_sha256"]) == 64
    assert Application.fetch_env!(:exos, Package) == %{@key => @snapshot}
    assert Enum.all?(@operations, &(&1.descriptor().effects == :read_only))
  end

  test "membership and the active generation affect the preview" do
    assert {:ok, %{result: %{"change" => "unchanged", "approval_required" => false}}} =
             dispatch("plan", %{@input | "name" => "jq"})

    assert {:ok, %{result: before}} = dispatch("plan", @input)
    configure(%{@snapshot | generation: "8"})
    assert {:ok, %{result: after_plan}} = dispatch("plan", @input)
    assert after_plan["base_generation"] == "8"
    refute before["plan_sha256"] == after_plan["plan_sha256"]
  end

  test "unknown selections, stale pins and caller-supplied bindings cannot invoke Nix" do
    assert {:ok, %{result: %{"names" => []}}} = search("missing")

    for operation <- ~w(metadata plan) do
      assert {:error, %{code: :not_found}} = dispatch(operation, %{@input | "name" => "missing"})

      assert {:error, %{code: :unavailable}} =
               dispatch(operation, %{@input | "revision" => String.duplicate("b", 40)})

      assert {:error, %{code: :invalid_input}} =
               dispatch(operation, Map.delete(@input, "revision"))

      for key <- ~w(source expression base_generation approval) do
        assert {:error, %{code: :invalid_input}} =
                 dispatch(operation, Map.put(@input, key, "other"))
      end
    end

    assert Application.fetch_env!(:exos, Package) == %{@key => @snapshot}
  end

  test "exact profile, host grant and signed scope are all required" do
    assert {:error, %{code: :unavailable}} = dispatch("plan", %{@input | "profile" => "other"})

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(
               %{@caller | scopes: ["package.search"]},
               "package.plan",
               "1",
               @input
             )

    Application.put_env(:exos, Package, %{{"other", "dev"} => @snapshot})
    assert {:error, %{code: :unavailable}} = search("")
    assert {:error, %{code: :unavailable}} = dispatch("plan", @input)
  end

  test "missing, inconsistent and oversized host snapshots fail closed" do
    for snapshot <- [
          nil,
          %{},
          %{@snapshot | index: "invalid"},
          %{@snapshot | installed: ["missing"]},
          %{@snapshot | system: "x86_64-linux"},
          %{@snapshot | generation: ""},
          %{@snapshot | index: String.duplicate(" ", 65_537)},
          %{
            @snapshot
            | index: CanonicalJSON.encode!(%{@index | "rev" => String.duplicate("c", 40)})
          },
          %{
            @snapshot
            | index: CanonicalJSON.encode!(put_in(@index, ["packages", "git", "version"], nil))
          }
        ] do
      configure(snapshot)
      assert {:error, %{code: :unavailable}} = search("")
    end
  end

  defp search(query), do: dispatch("search", %{"profile" => "dev", "query" => query})

  defp dispatch(operation, input),
    do: Dispatcher.dispatch(@caller, "package." <> operation, "1", input)

  defp configure(snapshot), do: Application.put_env(:exos, Package, %{@key => snapshot})
end
