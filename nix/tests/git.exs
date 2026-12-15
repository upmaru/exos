# Two independent release processes, one disposable profile and journal.
alias ExOS.{Catalog, Dispatcher, Package}
alias ExOS.Capability.{Approvals, Registry}
alias ExOS.Git.Version
alias ExOS.Package.{Adapter, Install, Plan, Preview, Profile, Rollback}

{:ok, _} = Application.ensure_all_started(:exos)
parent = System.fetch_env!("EXOS_STATE_DIRECTORY")
system = System.fetch_env!("EXOS_TEST_SYSTEM")
bundle = System.fetch_env!("EXOS_TEST_BUNDLE")
lock = System.fetch_env!("EXOS_TEST_LOCK") |> File.read!() |> Jason.decode!()
pin = lock["nodes"]["nixpkgs"]["locked"]
resource = %{"profile" => "dev"}

caller = %{
  target: "vm",
  gateway: "local",
  principal: "agent",
  scopes: ~w(git.version package.plan package.install package.preview package.rollback)
}

owner = %{caller | principal: "owner", scopes: ["approvals.decide"]}

{:ok, config} = Profile.provision(parent, {"vm", "dev"}, bundle, system, pin)
Application.put_env(:exos, Package, %{{"vm", "dev"} => config})
[bundle_pin] = Map.keys(config.state.catalogs)
enabled = %{{"vm", "dev", "git"} => [bundle_pin]}

grants =
  for op <- caller.scopes, into: %{} do
    {{"local", "agent", "vm", op, "1"}, [%{permissions: [op], resources: resource}]}
  end

decisions =
  for op <- ~w(package.install package.rollback), into: %{} do
    {{"local", "owner", "vm", op, "1"}, [%{permissions: owner.scopes, resources: resource}]}
  end

Application.put_env(:exos, Dispatcher, grants)
Application.put_env(:exos, Approvals, decisions)
for handler <- [Plan, Install, Preview, Rollback, Version], do: :ok = Registry.register(handler)

write = fn operation, input ->
  {:ok, %{result: review}} = Dispatcher.dry_run(caller, operation, "1", input)
  {:ok, :approve} = Approvals.decide(owner, review, :approve)

  {:ok, %{result: result}} =
    Dispatcher.dispatch(caller, operation, "1", input, review.approval_id)

  result
end

hidden = fn ->
  {:ok, %{results: []}} = Catalog.search(caller, %{"query" => "git.version"})
  {:error, %{code: :unavailable}} = Dispatcher.dispatch(caller, "git.version", "1", resource)
end

visible = fn ->
  {:ok, %{results: [%{operation_id: "git.version"}]}} =
    Catalog.search(caller, %{"query" => "git.version"})

  {:ok, %{result: %{"pin" => ^bundle_pin, "generation" => id, "version" => version}}} =
    Dispatcher.dispatch(caller, "git.version", "1", resource)

  executable = Path.join(config.state.root, "current/git/bin/git")
  {line, 0} = System.cmd(executable, ["--version"])
  true = String.trim(line) == "git version " <> version
  IO.puts("#{system} verified git #{version} in #{id}")
  id
end

checkpoint = Path.join(parent, "before-git")
hidden.()

case System.fetch_env!("EXOS_TEST_PHASE") do
  "install" ->
    selection = Map.merge(resource, %{"name" => "git", "revision" => pin["rev"]})
    {:ok, %{result: plan}} = Dispatcher.dispatch(caller, "package.plan", "1", selection)
    File.write!(checkpoint, plan["base_generation"])
    result = write.("package.install", Map.put(selection, "plan_sha256", plan["plan_sha256"]))
    hidden.()
    Application.put_env(:exos, Adapter, enabled)
    true = visible.() == result["generation"]

  "restart" ->
    Application.put_env(:exos, Adapter, enabled)
    visible.()

    Application.put_env(
      :exos,
      Dispatcher,
      Map.delete(grants, {"local", "agent", "vm", "git.version", "1"})
    )

    hidden.()
    Application.put_env(:exos, Dispatcher, grants)
    visible.()
    original = File.read!(checkpoint)
    request = Map.merge(resource, %{"change" => "rollback", "selection" => original})
    {:ok, %{result: plan}} = Dispatcher.dispatch(caller, "package.preview", "1", request)

    %{"generation" => ^original} =
      write.(
        "package.rollback",
        Map.merge(resource, %{"generation" => original, "plan_sha256" => plan["plan_sha256"]})
      )

    hidden.()
end
