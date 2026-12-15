# Run in a separate release with disposable private state and real store paths.
alias ExOS.{Dispatcher, Package}
alias ExOS.Capability.{Approvals, Registry}
alias ExOS.Package.{Install, Plan, Profile}

{:ok, _} = Application.ensure_all_started(:exos)
lock = System.fetch_env!("EXOS_TEST_LOCK") |> File.read!() |> Jason.decode!()
pin = lock["nodes"]["nixpkgs"]["locked"]
system = System.fetch_env!("EXOS_TEST_SYSTEM")
parent = System.fetch_env!("EXOS_STATE_DIRECTORY")
profiles = [{"legacy", "EXOS_TEST_LUA53"}, {"dev", "EXOS_TEST_LUA54"}]

bindings =
  for {profile, variable} <- profiles, into: %{} do
    key = {"vm", profile}
    {:ok, config} = Profile.provision(parent, key, System.fetch_env!(variable), system, pin)
    {key, config}
  end

Application.put_env(:exos, Package, bindings)
for handler <- [Plan, Package.List, Install], do: :ok = Registry.register(handler)
scopes = ~w(package.plan package.list package.install)
owner = %{gateway: "local", principal: "owner", target: "vm", scopes: ["approvals.decide"]}

grants =
  for {profile, _} <- profiles, op <- scopes, into: %{} do
    {{"local", profile, "vm", op, "1"},
     [%{permissions: [op], resources: %{"profile" => profile}}]}
  end

Application.put_env(:exos, Dispatcher, grants)

Application.put_env(:exos, Approvals, %{
  {"local", "owner", "vm", "package.install", "1"} =>
    for(
      {profile, _} <- profiles,
      do: %{permissions: owner.scopes, resources: %{"profile" => profile}}
    )
})

caller = fn profile -> %{owner | principal: profile, scopes: scopes} end
selection = fn profile -> %{"profile" => profile, "name" => "lua", "revision" => pin["rev"]} end

{:error, %{code: :unavailable}} =
  Dispatcher.dry_run(
    caller.("legacy"),
    "package.install",
    "1",
    Map.put(selection.("dev"), "plan_sha256", String.duplicate("0", 64))
  )

versions =
  for {profile, _} <- profiles do
    agent = caller.(profile)
    input = selection.(profile)

    {:ok, %{result: %{"packages" => []}}} =
      Dispatcher.dispatch(agent, "package.list", "1", %{"profile" => profile})

    {:ok, %{result: plan}} = Dispatcher.dispatch(agent, "package.plan", "1", input)
    install = Map.put(input, "plan_sha256", plan["plan_sha256"])
    {:ok, %{result: preview}} = Dispatcher.dry_run(agent, "package.install", "1", install)
    {:ok, :approve} = Approvals.decide(owner, preview, :approve)

    {:ok, %{result: result}} =
      Dispatcher.dispatch(agent, "package.install", "1", install, preview.approval_id)

    {profile, result["generation"], plan["version"]}
  end

[{_, _, first}, {_, _, second}] = versions
true = first != second

for {profile, generation, version} <- versions do
  pair = "lua=" <> version

  {:ok, %{result: %{"packages" => [^pair], "generation" => ^generation}}} =
    Dispatcher.dispatch(caller.(profile), "package.list", "1", %{"profile" => profile})

  executable = Path.join(bindings[{"vm", profile}].state.root, "current/lua/bin/lua")
  {output, 0} = System.cmd(executable, ["-v"], stderr_to_stdout: true)
  true = String.starts_with?(output, "Lua " <> version <> " ")
  IO.puts("#{system} #{profile} #{pair} #{generation}")
end
