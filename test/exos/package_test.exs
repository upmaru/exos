defmodule ExOS.PackageTest do
  use ExOS.DataCase

  alias ExOS.{CanonicalJSON, Dispatcher, Package}
  alias ExOS.Capability.{Approvals, Registry}
  alias ExOS.Package.{Install, Metadata, Plan, Profile, Search}

  @reads [Search, Metadata, Plan, Package.List]
  @operations [Install | @reads]
  @caller %{
    gateway: "local",
    target: "vm",
    principal: "agent",
    scopes: ~w(package.search package.metadata package.plan package.install package.list)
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
      for module <- [Dispatcher, Package, Approvals],
          do: {module, Application.fetch_env(:exos, module)}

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
    assert Enum.all?(@reads, &(&1.descriptor().effects == :read_only))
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

  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}

  describe "live profiles" do
    @describetag :tmp_dir
    setup %{tmp_dir: parent} do
      on_exit(fn -> File.rm_rf!(parent) end)
      File.chmod!(parent, 0o700)
      bundle = Path.join(parent, "bundle")
      for name <- ["git", "jq"], do: File.mkdir_p!(Path.join([bundle, "packages", name]))
      File.write!(Path.join(bundle, "index.json"), @snapshot.index)
      {:ok, dev} = Profile.provision(parent, @key, bundle, @snapshot.system, @pin)
      {:ok, prod} = Profile.provision(parent, {"vm", "prod"}, bundle, @snapshot.system, @pin)
      Application.put_env(:exos, Package, %{@key => dev, {"vm", "prod"} => prod})

      Application.put_env(:exos, Approvals, %{
        {"local", "owner", "vm", "package.install", "1"} => [
          %{permissions: @owner.scopes, resources: %{"profile" => "dev"}}
        ]
      })

      %{dev: dev, prod: prod, bundle: bundle}
    end

    test "install requires an exact approval and preserves previous selections", %{
      dev: dev,
      prod: prod,
      tmp_dir: parent
    } do
      before = File.read_link!(Path.join(prod.state.root, "current"))
      {input, id} = approved(@input)
      assert {:ok, %{result: %{"packages" => []}}} = dispatch("list", %{"profile" => "dev"})
      assert {:error, %{code: :approval_required}} = dispatch("install", input)
      assert {:error, %{code: :approval_required}} = install(%{input | "name" => "jq"}, id)

      assert {:ok, %{result: %{"generation" => first, "version" => "2.54.0"}}} =
               install(input, id)

      assert {:error, %{code: :approval_required}} = install(input, id)

      assert {:ok, %{result: %{"change" => "unchanged", "base_generation" => ^first}}} =
               dispatch("plan", @input)

      {input, id} = approved(%{@input | "name" => "jq"})
      assert {:ok, %{result: %{"generation" => second}}} = install(input, id)
      refute first == second
      assert {:ok, ^dev} = Profile.provision(parent, @key, dev.state.bundle, dev.system, dev.pin)

      assert {:ok,
              %{result: %{"packages" => ["git=2.54.0", "jq=1.8.2"], "generation" => ^second}}} =
               dispatch("list", %{"profile" => "dev"})

      assert File.read_link!(Path.join(prod.state.root, "current")) == before
    end

    test "neither profile paths nor unassigned resources can be supplied", %{prod: prod} do
      {input, id} = approved(@input)

      for profile <- ["prod", "../prod", "host", "guest", "core", "extension"] do
        assert {:error, %{code: :unavailable}} = dispatch("list", %{"profile" => profile})

        assert {:error, %{code: :unavailable}} =
                 Dispatcher.dry_run(@caller, "package.install", "1", %{
                   input
                   | "profile" => profile
                 })

        assert {:error, %{code: :approval_required}} =
                 install(%{input | "profile" => profile}, id)
      end

      assert {:error, %{code: :invalid_input}} =
               dispatch("install", Map.put(input, "root", prod.state.root))

      configure(prod)
      assert {:error, %{code: :unavailable}} = dispatch("list", %{"profile" => "dev"})
      assert {:error, %{code: :unavailable}} = install(input, id)
    end

    test "rejects stale plans and a missing pinned output leaves the prior selection intact", %{
      bundle: bundle
    } do
      {stale, first} = approved(@input)
      {jq, second} = approved(%{@input | "name" => "jq"})
      assert {:ok, _} = install(jq, second)
      assert {:error, %{code: :unavailable}} = install(stale, first)
      {git, third} = approved(@input)
      File.rmdir!(Path.join(bundle, "packages/git"))
      assert {:error, %{code: :unavailable}} = install(git, third)

      assert {:ok, %{result: %{"packages" => ["jq=1.8.2"]}}} =
               dispatch("list", %{"profile" => "dev"})
    end

    test "a stale or redirected current pointer cannot escape the assigned root", %{
      dev: dev,
      prod: prod
    } do
      {input, id} = approved(@input)
      current = Path.join(dev.state.root, "current")
      File.rm!(current)
      File.ln_s!(Path.join(prod.state.root, "current"), current)
      assert {:error, %{code: :unavailable}} = dispatch("list", %{"profile" => "dev"})
      assert {:error, %{code: :unavailable}} = install(input, id)
    end

    test "metadata-only snapshots cannot activate" do
      configure(@snapshot)
      {input, id} = approved(@input)
      assert {:error, %{code: :unavailable}} = install(input, id)
    end
  end

  defp approved(selection) do
    assert {:ok, %{result: plan}} = dispatch("plan", selection)
    input = Map.put(selection, "plan_sha256", plan["plan_sha256"])
    assert {:ok, %{result: preview}} = Dispatcher.dry_run(@caller, "package.install", "1", input)
    assert {:ok, :approve} = Approvals.decide(@owner, preview, :approve)
    {input, preview.approval_id}
  end

  defp install(input, id), do: Dispatcher.dispatch(@caller, "package.install", "1", input, id)

  defp search(query), do: dispatch("search", %{"profile" => "dev", "query" => query})

  defp dispatch(operation, input),
    do: Dispatcher.dispatch(@caller, "package." <> operation, "1", input)

  defp configure(snapshot), do: Application.put_env(:exos, Package, %{@key => snapshot})
end
