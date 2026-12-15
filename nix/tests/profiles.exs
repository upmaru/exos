# Run in a separate release with disposable private state and real store paths.
alias ExOS.{Dispatcher, Package}
alias ExOS.Capability.{Approvals, Registry}
alias ExOS.Package.{Generations, Install, Plan, Preview, Profile, Remove, Rollback, Update}

{:ok, _} = Application.ensure_all_started(:exos)
lock = System.fetch_env!("EXOS_TEST_LOCK") |> File.read!() |> Jason.decode!()
pin = lock["nodes"]["nixpkgs"]["locked"]
system = System.fetch_env!("EXOS_TEST_SYSTEM")
parent = System.fetch_env!("EXOS_STATE_DIRECTORY")
profiles = [{"legacy", "EXOS_TEST_LUA53"}, {"dev", "EXOS_TEST_LUA54"}]

bindings =
  for {profile, variable} <- profiles, into: %{} do
    key = {"vm", profile}

    alternatives =
      if profile == "legacy", do: [{System.fetch_env!("EXOS_TEST_LUA54"), pin}], else: []

    {:ok, config} =
      Profile.provision(parent, key, System.fetch_env!(variable), system, pin, alternatives)

    {key, config}
  end

Application.put_env(:exos, Package, bindings)

for handler <- [Plan, Package.List, Install, Generations, Preview, Remove, Update, Rollback],
    do: :ok = Registry.register(handler)

writes = ~w(package.install package.remove package.update package.rollback)
scopes = ~w(package.plan package.list package.generations package.preview) ++ writes
owner = %{gateway: "local", principal: "owner", target: "vm", scopes: ["approvals.decide"]}

grants =
  for {profile, _} <- profiles, op <- scopes, into: %{} do
    {{"local", profile, "vm", op, "1"},
     [%{permissions: [op], resources: %{"profile" => profile}}]}
  end

Application.put_env(:exos, Dispatcher, grants)

approvals =
  for op <- writes, into: %{} do
    grants =
      for {profile, _} <- profiles,
          do: %{permissions: owner.scopes, resources: %{"profile" => profile}}

    {{"local", "owner", "vm", op, "1"}, grants}
  end

Application.put_env(:exos, Approvals, approvals)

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

[{"legacy", original, first}, {"dev", _, second}] = versions
true = first != second

verify = fn {profile, generation, version} ->
  pair = "lua=" <> version

  {:ok, %{result: %{"packages" => [^pair], "generation" => ^generation}}} =
    Dispatcher.dispatch(caller.(profile), "package.list", "1", %{"profile" => profile})

  executable = Path.join(bindings[{"vm", profile}].state.root, "current/lua/bin/lua")
  {output, 0} = System.cmd(executable, ["-v"], stderr_to_stdout: true)
  true = String.starts_with?(output, "Lua " <> version <> " ")
  IO.puts("#{system} #{profile} #{pair} #{generation}")
end

Enum.each(versions, verify)
agent = caller.("legacy")

history = fn ->
  {:ok, %{result: result}} =
    Dispatcher.dispatch(agent, "package.generations", "1", %{"profile" => "legacy", "after" => ""})

  result
end

change = fn action, field, selection ->
  operation = "package." <> action
  request = %{"profile" => "legacy", "change" => action, "selection" => selection}
  {:ok, %{result: plan}} = Dispatcher.dispatch(agent, "package.preview", "1", request)
  input = %{"profile" => "legacy", field => selection, "plan_sha256" => plan["plan_sha256"]}
  {:ok, %{result: preview}} = Dispatcher.dry_run(agent, operation, "1", input)
  {:ok, :approve} = Approvals.decide(owner, preview, :approve)

  {:ok, %{result: result}} =
    Dispatcher.dispatch(agent, operation, "1", input, preview.approval_id)

  true = result == Map.take(plan, Map.keys(result))
  result
end

before = history.()
[update_pin] = before["pins"] -- [before["pin"]]
updated = change.("update", "pin", update_pin)
verify.({"legacy", updated["generation"], second})
%{"packages" => []} = change.("remove", "name", "lua")
false = File.exists?(Path.join(bindings[{"vm", "legacy"}].state.root, "current/lua"))
true = original in history.()["generations"]
%{"generation" => ^original} = change.("rollback", "generation", original)
true = history.()["pin"] == before["pin"]
Enum.each(versions, verify)
