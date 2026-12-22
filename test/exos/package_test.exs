defmodule ExOS.PackageTest do
  use ExOS.DataCase

  alias ExOS.{CanonicalJSON, Dispatcher, Package}
  alias ExOS.Capability.{Approvals, Audit, Registry}
  alias ExOS.Package.{Install, Metadata, Plan, Profile, Search}

  @reads [Search, Metadata, Plan, Package.List, Package.Preview, Package.Generations]
  @writes [Install, Package.Update, Package.Remove, Package.Rollback]
  @operations @writes ++ @reads
  @caller %{
    gateway: "local",
    target: "vm",
    principal: "agent",
    scopes: Enum.map(@operations, & &1.descriptor().operation_id)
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
    provision_reader()

    previous =
      for module <- [Dispatcher, Package, Approvals, Audit],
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

      approvals =
        for module <- @writes, into: %{} do
          {{"local", "owner", "vm", module.descriptor().operation_id, "1"},
           [%{permissions: @owner.scopes, resources: %{"profile" => "dev"}}]}
        end

      Application.put_env(:exos, Approvals, approvals)
      Application.put_env(:exos, Audit, %{{"local", "owner", "vm"} => ["journal.read"]})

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
      assert {:error, %{code: :unavailable, correlation_id: correlation}} = install(git, third)

      assert {:ok, [intent, outcome]} =
               Audit.lookup(%{@owner | scopes: ["journal.read"]}, correlation)

      assert intent.metadata["approval_id"] == third
      assert outcome.metadata["code"] == "unavailable"
      assert outcome.metadata["intent_sequence"] == intent.sequence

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

    test "a pinned update, removal and selected rollback restore the exact source after reopening",
         ctx do
      {dev, pin, destination} = provision_update(ctx)
      original = install_git()
      initial = history()
      assert initial["generation"] == original
      assert preview("update", destination)["packages"] == ["git=2.55"]
      assert history() == initial

      assert %{
               "revision" => revision,
               "nar_hash" => hash,
               "packages" => ["git=2.55"],
               "generation" => updated
             } =
               change("update", "pin", destination)

      assert revision == pin["rev"]
      assert hash == pin["narHash"]

      assert {:ok, %{result: %{"version" => "2.55"}}} =
               dispatch("metadata", %{@input | "revision" => revision})

      assert {:error, %{code: :unavailable}} = dispatch("metadata", @input)

      assert {:ok, ^dev} =
               Profile.provision(ctx.tmp_dir, @key, ctx.bundle, dev.system, @pin, [
                 {Path.join(ctx.tmp_dir, "new"), pin}
               ])

      assert %{"packages" => []} = change("remove", "name", "git")
      assert history()["pin"] == destination
      ids = history()["generations"]
      assert original in ids and updated in ids
      assert history(hd(ids))["generations"] == tl(ids)

      assert %{"packages" => ["git=2.54.0"], "generation" => ^original} =
               change("rollback", "generation", original)

      assert history()["pin"] == initial["pin"]
      assert history()["generations"] == ids

      assert {:ok, %{result: %{"revision" => revision, "nar_hash" => hash}}} =
               dispatch("list", %{"profile" => "dev"})

      assert revision == @pin["rev"] and hash == @pin["narHash"]
      assert %{"generation" => ^updated} = change("update", "pin", destination)
    end

    test "update cannot silently drop a second selection or use an unknown pin", ctx do
      {_, _, destination} = provision_update(ctx)
      install_git()
      {input, id} = approved(%{@input | "name" => "jq"})
      assert {:ok, _} = install(input, id)
      before = history()

      for pin <- [destination, @pin["rev"], "../other"] do
        assert {:error, _} = dispatch("preview", change_request("update", pin))
      end

      assert history() == before
      assert %{"packages" => ["git=2.54.0"]} = change("remove", "name", "jq")
      assert %{"packages" => ["git=2.55"]} = change("update", "pin", destination)
    end

    test "an approval cannot outlive its base generation or authorize a different action", ctx do
      {_, _, destination} = provision_update(ctx)
      install_git()
      {input, id} = authorize_change("remove", "name", "git")

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, "package.remove", "1", %{input | "name" => "jq"}, id)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(
                 @caller,
                 "package.update",
                 "1",
                 %{
                   "profile" => "dev",
                   "pin" => destination,
                   "plan_sha256" => input["plan_sha256"]
                 },
                 id
               )

      change("update", "pin", destination)

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "package.remove", "1", input, id)

      assert {:ok, %{result: %{"packages" => ["git=2.55"]}}} =
               dispatch("list", %{"profile" => "dev"})
    end

    test "rollback rechecks retained links and refuses redirected or unknown generations", ctx do
      original = install_git()
      change("remove", "name", "git")
      {input, id} = authorize_change("rollback", "generation", original)
      root = ctx.dev.state.root
      before = File.read_link!(Path.join(root, "current"))
      link = Path.join([root, original, "git"])
      File.rm!(link)
      File.ln_s!(ctx.prod.state.root, link)
      refute original in history()["generations"]

      for selection <- [original, "../current", String.duplicate("a", 64)] do
        assert {:error, _} = dispatch("preview", change_request("rollback", selection))
      end

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "package.rollback", "1", input, id)

      assert before == File.read_link!(Path.join(root, "current"))
    end

    test "pin access is profile-scoped and revoked pins cannot authorize a write", ctx do
      {_, _, destination} = provision_update(ctx)
      install_git()
      {input, id} = authorize_change("update", "pin", destination)
      before = history()

      assert {:error, %{code: :unavailable}} =
               dispatch("generations", %{"profile" => "prod", "after" => ""})

      assert {:error, %{code: :unavailable}} =
               dispatch("preview", %{change_request("update", destination) | "profile" => "prod"})

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(
                 @caller,
                 "package.update",
                 "1",
                 %{input | "profile" => "prod"},
                 id
               )

      configure(ctx.dev)

      assert {:error, %{code: :not_found}} =
               Dispatcher.dispatch(@caller, "package.update", "1", input, id)

      assert history()["generation"] == before["generation"]
      assert history()["pins"] == [before["pin"]]
    end

    test "refuses missing outputs and invalid alternative locks", ctx do
      {_, _, destination} = provision_update(ctx)
      install_git()
      path = Path.join(ctx.tmp_dir, "new")

      assert {:error, :unavailable} =
               Profile.provision(ctx.tmp_dir, @key, ctx.bundle, @snapshot.system, @pin, [
                 {path, @pin}
               ])

      {input, id} = authorize_change("update", "pin", destination)
      before = history()
      File.rmdir!(Path.join(path, "packages/git"))

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "package.update", "1", input, id)

      assert history() == before
    end

    test "a competing writer cannot overwrite a plan while readers see complete generations" do
      git = install_git()
      {jq, add} = approved(%{@input | "name" => "jq"})
      {remove, drop} = authorize_change("remove", "name", "git")
      before = history()
      pause_activation([:prepared, :published])
      writer = Task.async(fn -> install(jq, add) end)

      assert_receive {:prepared, worker}, 2_000
      assert history() == before

      assert {:ok, %{result: %{"generation" => ^git, "packages" => ["git=2.54.0"]}}} =
               dispatch("list", %{"profile" => "dev"})

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "package.remove", "1", remove, drop)

      send(worker, :resume)

      assert_receive {:published, ^worker}, 2_000

      assert {:ok, %{result: %{"generation" => both, "packages" => ["git=2.54.0", "jq=1.8.2"]}}} =
               dispatch("list", %{"profile" => "dev"})

      refute both == git
      send(worker, :resume)
      assert {:ok, %{result: %{"generation" => ^both}}} = Task.await(writer)
      assert history()["generation"] == both
    end

    test "retries verify the original or current plan without publishing again", %{dev: dev} do
      {input, id} = approved(@input)

      assert {:ok, %{result: %{"change" => "install", "generation" => first}}} =
               install(input, id)

      before = history()
      link = Path.join(dev.state.root, "current")
      inode = File.lstat!(link).inode
      assert {:error, %{code: :approval_required}} = install(input, id)

      {unchanged, fresh} = approved(@input)

      for {request, approval} <- [{input, approve_install(input)}, {unchanged, fresh}] do
        assert {:ok, %{result: %{"change" => "unchanged", "generation" => ^first}}} =
                 install(request, approval)
      end

      wrong = %{input | "plan_sha256" => String.duplicate("0", 64)}
      assert {:error, %{code: :unavailable}} = install(wrong, approve_install(wrong))
      assert history() == before
      assert File.lstat!(link).inode == inode
    end

    test "losing a realized output after staging cannot publish a broken profile", ctx do
      before = history()
      {input, id} = approved(@input)
      pause_activation([:prepared])
      writer = Task.async(fn -> install(input, id) end)
      assert_receive {:prepared, worker}, 2_000
      File.rmdir!(Path.join(ctx.bundle, "packages/git"))
      send(worker, :resume)
      assert {:error, %{code: :unavailable}} = Task.await(writer)
      assert history() == before

      assert Enum.sort(File.ls!(ctx.dev.state.root)) ==
               Enum.sort(["current" | before["generations"]])
    end

    test "a killed worker leaves no unpublished selection for the next writer", %{dev: dev} do
      {input, id} = approved(@input)
      before = history()
      hook = pause_activation([:prepared])
      writer = Task.async(fn -> install(input, id) end)
      assert_receive {:prepared, worker}, 2_000
      Process.exit(worker, :kill)
      assert {:error, %{code: :indeterminate}} = Task.await(writer)
      :telemetry.detach(hook)

      assert history() == before
      assert {:ok, _} = File.read_link(Path.join(dev.state.root, "pending"))
      {jq, approval} = approved(%{@input | "name" => "jq"})
      assert {:ok, _} = install(jq, approval)

      assert {:ok, %{result: %{"packages" => ["jq=1.8.2"]}}} =
               dispatch("list", %{"profile" => "dev"})

      assert length(history()["generations"]) == 2

      assert Enum.sort(File.ls!(dev.state.root)) ==
               Enum.sort(["current" | history()["generations"]])
    end

    test "aborting a rollback preserves the retained target across reopen", ctx do
      git = install_git()
      change("remove", "name", "git")
      before = history()
      {input, id} = authorize_change("rollback", "generation", git)
      hook = pause_activation([:prepared])

      writer =
        Task.async(fn -> Dispatcher.dispatch(@caller, "package.rollback", "1", input, id) end)

      assert_receive {:prepared, worker}, 2_000
      Process.exit(worker, :kill)
      assert {:error, %{code: :indeterminate}} = Task.await(writer)
      :telemetry.detach(hook)
      assert {:ok, _} = Profile.provision(ctx.tmp_dir, @key, ctx.bundle, @snapshot.system, @pin)
      assert history() == before
      assert %{"generation" => ^git} = change("rollback", "generation", git)
    end

    test "malformed or contradictory pending state blocks reopening and activation", ctx do
      git = install_git()
      marker = Path.join(ctx.dev.state.root, "pending")

      pending =
        Enum.join(
          [String.duplicate("a", 64), String.duplicate("b", 64), "new", ExOS.UUIDv7.generate()],
          ":"
        )

      for value <- ["../../outside", pending] do
        File.ln_s!(value, marker)

        assert {:error, :unavailable} =
                 Profile.provision(ctx.tmp_dir, @key, ctx.bundle, @snapshot.system, @pin)

        {input, id} = approved(%{@input | "name" => "jq"})
        assert {:error, %{code: :unavailable}} = install(input, id)
        assert File.read_link!(marker) == value
        assert File.read_link!(Path.join(ctx.dev.state.root, "current")) == git
        File.rm!(marker)
      end
    end

    test "metadata-only snapshots cannot activate" do
      configure(@snapshot)
      {input, id} = approved(@input)
      assert {:error, %{code: :unavailable}} = install(input, id)
    end
  end

  defp provision_update(ctx) do
    path = Path.join(ctx.tmp_dir, "new")

    pin = %{
      "rev" => String.duplicate("b", 40),
      "narHash" => "sha256-" <> Base.encode64(<<1::256>>)
    }

    index =
      Map.merge(@index, pin)
      |> put_in(["packages"], %{"git" => %{"version" => "2.55", "description" => "Git"}})

    File.mkdir_p!(Path.join(path, "packages/git"))
    File.write!(Path.join(path, "index.json"), CanonicalJSON.encode!(index))

    assert {:ok, dev} =
             Profile.provision(ctx.tmp_dir, @key, ctx.bundle, @snapshot.system, @pin, [
               {path, pin}
             ])

    configure(dev)
    result = history()
    [destination] = result["pins"] -- [result["pin"]]
    {dev, pin, destination}
  end

  defp install_git do
    {input, id} = approved(@input)
    assert {:ok, %{result: %{"generation" => generation}}} = install(input, id)
    generation
  end

  defp history(cursor \\ "") do
    assert {:ok, %{result: result}} =
             dispatch("generations", %{"profile" => "dev", "after" => cursor})

    result
  end

  defp change_request(action, value),
    do: %{"profile" => "dev", "change" => action, "selection" => value}

  defp preview(action, value) do
    assert {:ok, %{result: plan}} = dispatch("preview", change_request(action, value))
    plan
  end

  defp authorize_change(action, field, value) do
    plan = preview(action, value)
    input = %{"profile" => "dev", field => value, "plan_sha256" => plan["plan_sha256"]}
    assert {:error, %{code: :approval_required}} = dispatch(action, input)

    assert {:ok, %{result: review}} =
             Dispatcher.dry_run(@caller, "package." <> action, "1", input)

    assert {:ok, :approve} = Approvals.decide(@owner, review, :approve)
    {input, review.approval_id}
  end

  defp change(action, field, value) do
    {input, id} = authorize_change(action, field, value)

    assert {:ok, %{result: result}} =
             Dispatcher.dispatch(@caller, "package." <> action, "1", input, id)

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch(@caller, "package." <> action, "1", input, id)

    result
  end

  defp approved(selection) do
    assert {:ok, %{result: plan}} = dispatch("plan", selection)
    input = Map.put(selection, "plan_sha256", plan["plan_sha256"])
    {input, approve_install(input)}
  end

  defp approve_install(input) do
    assert {:ok, %{result: preview}} = Dispatcher.dry_run(@caller, "package.install", "1", input)
    assert {:ok, :approve} = Approvals.decide(@owner, preview, :approve)
    preview.approval_id
  end

  defp pause_activation(phases) do
    hook = make_ref()
    events = for phase <- phases, do: [:exos, :package, :activation, phase]
    :ok = :telemetry.attach_many(hook, events, &__MODULE__.pause/4, self())
    on_exit(fn -> :telemetry.detach(hook) end)
    hook
  end

  def pause(event, _, _, test) do
    send(test, {List.last(event), self()})

    receive do
      :resume -> :ok
    end
  end

  defp install(input, id), do: Dispatcher.dispatch(@caller, "package.install", "1", input, id)

  defp search(query), do: dispatch("search", %{"profile" => "dev", "query" => query})

  defp dispatch(operation, input),
    do: Dispatcher.dispatch(@caller, "package." <> operation, "1", input)

  defp configure(snapshot), do: Application.put_env(:exos, Package, %{@key => snapshot})
end
