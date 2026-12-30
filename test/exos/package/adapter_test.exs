defmodule ExOS.Package.AdapterTest do
  use ExOS.DataCase

  alias ExOS.{CanonicalJSON, Catalog, Dispatcher, Package}
  alias ExOS.Capability.{Approvals, Registry, Runtime}
  alias ExOS.Git.Version
  alias ExOS.Journal.Reader

  alias ExOS.Package.{
    Adapter,
    Generations,
    Install,
    Plan,
    Preview,
    Profile,
    Remove,
    Rollback,
    Update
  }

  # Only exercise dispatch to the trusted handler. No repository access.
  defmodule Fixture do
    @behaviour ExOS.Capability

    @impl true
    def descriptor do
      version = Version.descriptor()
      text = Package.string(128)

      schema = %{
        version.input_schema
        | "properties" => %{"profile" => text, "workspace" => text},
          "required" => ["profile", "workspace"]
      }

      %{
        version
        | operation_id: "git.fixture",
          description: "Exercise a fixture repository.",
          permissions: ["git.fixture"],
          input_schema: schema,
          resource_fields: ["profile", "workspace"],
          namespace_field: nil,
          effects: :destructive,
          approval: :required,
          idempotent: false,
          rollback: :unsupported
      }
    end

    @impl true
    def execute(context, input) do
      send(ExOS.Package.AdapterTest, {:called, context.package, self()})

      receive do
        :finish -> Version.execute(context, input)
      end
    end
  end

  defmodule Unscoped do
    def descriptor, do: %{Version.descriptor() | resource_fields: []}
    defdelegate execute(context, input), to: Version
  end

  @modules [Generations, Install, Plan, Preview, Remove, Rollback, Update, Version, Fixture]
  @pin %{"rev" => String.duplicate("a", 40), "narHash" => "sha256-" <> Base.encode64(<<0::256>>)}
  @dev %{"profile" => "dev"}
  @prod %{"profile" => "prod"}
  @resources Map.put(@dev, "workspace", "one")
  @caller %{
    gateway: "local",
    principal: "agent",
    target: "vm",
    scopes: ~w(git.version git.fixture)
  }
  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}
  @operator %{
    @caller
    | principal: "operator",
      scopes:
        ~w(package.generations package.install package.plan package.preview package.rollback package.remove package.update)
  }
  @moduletag :tmp_dir

  setup %{tmp_dir: parent} do
    provision_reader()
    Process.register(self(), __MODULE__)

    previous =
      for key <- [Adapter, Package, Dispatcher, Approvals],
          do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for module <- @modules, do: Registry.withdraw(module.descriptor().operation_id)

      for {key, value} <- previous do
        case value do
          {:ok, env} -> Application.put_env(:exos, key, env)
          :error -> Application.delete_env(:exos, key)
        end
      end

      File.rm_rf!(parent)
    end)

    File.chmod!(parent, 0o700)
    bundle = bundle(parent, "2.54.0")
    other = bundle(parent, "2.55.0")

    profiles =
      for name <- ["dev", "prod"], into: %{} do
        key = {"vm", name}

        {:ok, config} =
          Profile.provision(parent, key, bundle, "aarch64-linux", @pin, [{other, @pin}])

        {key, config}
      end

    Application.put_env(:exos, Package, profiles)
    Application.delete_env(:exos, Adapter)
    register()

    grants =
      for module <- @modules, into: %{} do
        d = module.descriptor()

        {principal, bindings} =
          case d.operation_id do
            "git.fixture" -> {"agent", [@resources]}
            "git.version" -> {"agent", [@dev, @prod]}
            _ -> {"operator", [@dev, @prod]}
          end

        {key(principal, d.operation_id),
         Enum.map(bindings, &%{resources: &1, permissions: d.permissions})}
      end

    decisions =
      for {{_, _, _, op, _}, bindings} <- grants, into: %{} do
        {key("owner", op), Enum.map(bindings, &%{&1 | permissions: @owner.scopes})}
      end

    Application.put_env(:exos, Dispatcher, grants)
    Application.put_env(:exos, Approvals, decisions)

    %{"generation" => empty, "pin" => pin, "pins" => pins} =
      read("package.generations", Map.put(@dev, "after", ""))

    [other_pin] = pins -- [pin]

    %{
      bundle: bundle,
      grants: grants,
      empty: empty,
      pin: pin,
      other_pin: other_pin,
      dev: profiles[{"vm", "dev"}]
    }
  end

  test "explicit enablement follows install, rollback, reactivation and removal", ctx do
    enable([ctx.pin])
    hidden()
    git = install(@dev, "git")
    visible(git)
    {request, id} = approved(@caller, "git.fixture", @resources)
    task = Task.async(fn -> Dispatcher.dispatch(@caller, "git.fixture", "1", request, id) end)
    assert_receive {:called, binding, worker}, 2_000
    assert {:error, :unavailable} = Package.locked({"vm", "dev"}, fn -> :acquired end)
    assert :acquired = Package.locked({"vm", "prod"}, fn -> :acquired end)
    send(worker, :finish)
    assert {:ok, _} = Task.await(task)
    assert binding.generation == git
    assert binding.executable == Path.join(ctx.bundle, "packages/git/bin/git")

    assert :error = Registry.resolve("git.fixture")
    assert {:ok, {_, Fixture}} = Registry.resolve("git.fixture", "vm", @resources)
    assert {:ok, %{result: pending}} = Dispatcher.dry_run(@caller, "git.fixture", "1", @resources)
    {stale, id} = approved(@caller, "git.fixture", @resources)
    change("rollback", "generation", ctx.empty)
    hidden()
    assert :error = Registry.resolve("git.fixture", "vm", @resources)
    assert {:error, :approval_required} = Approvals.decide(@owner, pending, :approve)

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch(@caller, "git.fixture", "1", stale, id)

    refute_received {:called, _, _}
    change("rollback", "generation", git)
    visible(git)
    change("remove", "name", "git")
    hidden()
  end

  test "install alone, a different target, a different profile or the wrong pin cannot enable Git",
       ctx do
    git = install(@dev, "git")
    install(@prod, "git")
    hidden()
    Application.put_env(:exos, Adapter, %{{"other", "dev", "git"} => [ctx.pin]})
    hidden()
    enable([ctx.other_pin])
    hidden()
    enable([ctx.pin])
    visible(git)
    assert [] == Dispatcher.discover(@caller, @prod)

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(@caller, "git.version", "1", @prod)

    Application.delete_env(:exos, Adapter)
    hidden()
  end

  test "an allowed pin still needs compatible Git and a usable executable", ctx do
    enable([ctx.pin, ctx.other_pin])
    git = install(@dev, "git")
    executable = Path.join(ctx.bundle, "packages/git/bin/git")
    File.chmod!(executable, 0o600)
    hidden()
    File.chmod!(executable, 0o755)
    visible(git)
    change("update", "pin", ctx.other_pin)
    hidden()
    change("rollback", "generation", git)
    visible(git)
    File.rm!(executable)
    hidden()
  end

  test "cached documents never confer authority after caller, policy or runtime changes", ctx do
    enable([ctx.pin])
    git = install(@dev, "git")
    visible(git)
    hidden(%{@caller | principal: "second"})
    hidden(%{@caller | scopes: []})
    assert [] == Dispatcher.discover(@caller, %{@resources | "workspace" => "two"})

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dry_run(@caller, "git.fixture", "1", %{@resources | "workspace" => "two"})

    task =
      queue_dispatch(
        fn -> Dispatcher.dispatch(@caller, "git.version", "1", @dev) end,
        fn -> Application.put_env(:exos, Dispatcher, %{}) end
      )

    assert {:error, %{code: :unavailable}} = Task.await(task)
    hidden()
    Application.put_env(:exos, Dispatcher, ctx.grants)
    visible(git)

    :ok = Supervisor.terminate_child(ExOS.Supervisor, Runtime)
    {:ok, _} = Supervisor.restart_child(ExOS.Supervisor, Runtime)
    hidden()
    register()
    visible(git)
  end

  test "disabling Git while a decision is queued leaves the preview undecided", ctx do
    enable([ctx.pin])
    install(@dev, "git")
    assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, "git.fixture", "1", @resources)

    task =
      queue_dispatch(
        fn -> Approvals.decide(@owner, plan, :approve) end,
        fn -> Application.delete_env(:exos, Adapter) end
      )

    assert {:error, :approval_required} = Task.await(task)
    enable([ctx.pin])
    assert {:ok, :deny} = Approvals.decide(@owner, plan, :deny)
  end

  test "an approver stops seeing a request once Git is disabled for its profile", ctx do
    enable([ctx.pin])
    install(@dev, "git")
    {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, "git.fixture", "1", @resources)
    approver = Map.merge(@owner, %{api_version: "1", generation: nil})

    shown = fn ->
      {:ok, %{entries: entries}} = Reader.page(approver, 0)
      for %{"metadata" => %{"approval_id" => id}} <- entries, do: id
    end

    assert shown.() == [plan.approval_id]
    Application.delete_env(:exos, Adapter)
    assert shown.() == []
    enable([ctx.pin])
    assert shown.() == [plan.approval_id]
  end

  test "a queued call rechecks opt-in and an unresolved activation hides the adapter", ctx do
    enable([ctx.pin])
    git = install(@dev, "git")

    task =
      queue_dispatch(
        fn -> Dispatcher.dispatch(@caller, "git.version", "1", @dev) end,
        fn -> Application.delete_env(:exos, Adapter) end
      )

    assert {:error, %{code: :unavailable}} = Task.await(task)
    enable([ctx.pin])
    visible(git)
    File.ln_s!("invalid", Path.join(ctx.dev.state.root, "pending"))
    hidden()
  end

  test "profile snapshots and unscoped declarations cannot bypass the adapter", ctx do
    assert {:error, :invalid_capability} = Registry.register(Unscoped)
    enable([ctx.pin])

    static = %{
      system: "aarch64-linux",
      index: File.read!(Path.join(ctx.bundle, "index.json")),
      pin: @pin,
      generation: "7",
      installed: ["git"]
    }

    Application.put_env(:exos, Package, %{{"vm", "dev"} => static})
    hidden()
  end

  defp bundle(parent, version) do
    path = Path.join(parent, version)
    executable = Path.join(path, "packages/git/bin/git")
    File.mkdir_p!(Path.dirname(executable))
    File.write!(executable, "fixture")
    File.chmod!(executable, 0o755)

    index =
      Map.merge(@pin, %{
        "system" => "aarch64-linux",
        "packages" => %{"git" => %{"version" => version, "description" => "Git"}}
      })

    File.write!(Path.join(path, "index.json"), CanonicalJSON.encode!(index))
    path
  end

  defp register do
    for module <- @modules, do: :ok = Registry.register(module)
  end

  defp key(principal, op), do: {"local", principal, "vm", op, "1"}
  defp enable(pins), do: Application.put_env(:exos, Adapter, %{{"vm", "dev", "git"} => pins})

  defp visible(generation) do
    assert {:ok, %{results: [%{operation_id: "git.fixture"}]}} =
             Catalog.search(@caller, %{"query" => "git.fixture"})

    assert {:ok, %{results: [_]}} = Catalog.search(@caller, %{"query" => "fixture repository"})
    assert {:ok, %{operations: [_, _]}} = Catalog.list(@caller)
    assert [descriptor] = Dispatcher.discover(@caller, @resources)
    assert descriptor.operation_id == "git.fixture"

    assert {:ok, %{result: %{"generation" => ^generation, "version" => "2.54.0"} = result}} =
             Dispatcher.dispatch(@caller, "git.version", "1", @dev)

    assert Map.keys(result) |> Enum.sort() == ~w(generation pin version)
  end

  defp hidden(caller \\ @caller) do
    assert {:ok, %{operations: []}} = Catalog.list(caller)
    assert {:ok, %{results: []}} = Catalog.search(caller, %{"query" => "git.fixture"})
    assert {:ok, %{results: []}} = Catalog.search(caller, %{"query" => "fixture repository"})
    assert [] == Dispatcher.discover(caller, @resources)
    assert {:error, :unavailable} = Dispatcher.describe(caller, "git.fixture")
    assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(caller, "git.version", "1", @dev)

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dry_run(caller, "git.fixture", "1", @resources)
  end

  defp read(op, input) do
    assert {:ok, %{result: result}} = Dispatcher.dispatch(@operator, op, "1", input)
    result
  end

  defp approved(caller, op, input) do
    assert {:ok, %{result: plan}} = Dispatcher.dry_run(caller, op, "1", input)
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    {input, plan.approval_id}
  end

  defp write(op, input) do
    {input, id} = approved(@operator, op, input)
    assert {:ok, %{result: result}} = Dispatcher.dispatch(@operator, op, "1", input, id)
    result
  end

  defp install(resource, name) do
    input = Map.merge(resource, %{"name" => name, "revision" => @pin["rev"]})
    plan = read("package.plan", input)
    write("package.install", Map.put(input, "plan_sha256", plan["plan_sha256"]))["generation"]
  end

  defp change(action, field, value) do
    plan = read("package.preview", Map.merge(@dev, %{"change" => action, "selection" => value}))

    write(
      "package." <> action,
      Map.merge(@dev, %{field => value, "plan_sha256" => plan["plan_sha256"]})
    )
  end
end
