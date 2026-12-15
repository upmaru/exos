# Three invocations of the packaged release share one disposable profile and DB.
# Stop the entire BEAM inside the dispatch worker on either side of the rename.
alias ExOS.{Dispatcher, Package}
alias ExOS.Capability.{Approvals, Audit, Registry}
alias ExOS.Package.{Generations, Install, Plan, Profile}

defmodule RecoveryProbe do
  def stop(_event, _, %{correlation_id: id}, {file, request}) do
    File.write!(file, Jason.encode!(Map.put(request, "correlation", id)))
    System.halt(86)
  end

  def observe(event, _, %{correlation_id: id}, pid) do
    send(pid, {List.last(event), id})
  end
end

{:ok, _} = Application.ensure_all_started(:exos)
phase = System.fetch_env!("EXOS_TEST_PHASE")
parent = System.fetch_env!("EXOS_STATE_DIRECTORY")
file = Path.join(parent, "probe.json")
lock = System.fetch_env!("EXOS_TEST_LOCK") |> File.read!() |> Jason.decode!()
pin = lock["nodes"]["nixpkgs"]["locked"]
bundle = System.fetch_env!("EXOS_TEST_LUA53")
system = System.fetch_env!("EXOS_TEST_SYSTEM")
key = {"vm", "test"}
events = for phase <- [:aborted, :committed], do: [:exos, :package, :activation, phase]
:ok = :telemetry.attach_many("observe", events, &RecoveryProbe.observe/4, self())
{:ok, config} = Profile.provision(parent, key, bundle, system, pin)
Application.put_env(:exos, Package, %{key => config})
for handler <- [Plan, Install, Package.List, Generations], do: :ok = Registry.register(handler)

resource = %{"profile" => "test"}
op = "package.install"

agent = %{
  gateway: "local",
  principal: "agent",
  target: "vm",
  scopes: ~w(package.install package.plan package.list package.generations)
}

owner = %{agent | principal: "owner", scopes: ["approvals.decide"]}

grants =
  for scope <- agent.scopes, into: %{} do
    {{"local", "agent", "vm", scope, "1"}, [%{permissions: [scope], resources: resource}]}
  end

Application.put_env(:exos, Dispatcher, grants)

Application.put_env(:exos, Approvals, %{
  {"local", "owner", "vm", op, "1"} => [%{permissions: owner.scopes, resources: resource}]
})

Application.put_env(:exos, Audit, %{{"local", "owner", "vm"} => ["journal.read"]})

{:ok, %{result: list}} = Dispatcher.dispatch(agent, "package.list", "1", resource)

{:ok, %{result: history}} =
  Dispatcher.dispatch(agent, "package.generations", "1", Map.put(resource, "after", ""))

true = Enum.sort(File.ls!(config.state.root)) == Enum.sort(["current" | history["generations"]])

input =
  if phase == "prepared" do
    selection = Map.merge(resource, %{"name" => "lua", "revision" => pin["rev"]})
    {:ok, %{result: plan}} = Dispatcher.dispatch(agent, "package.plan", "1", selection)
    Map.put(selection, "plan_sha256", plan["plan_sha256"])
  else
    %{"correlation" => correlation, "input" => input, "approval" => approval} =
      File.read!(file) |> Jason.decode!()

    expected = if phase == "published", do: :aborted, else: :committed

    receive do
      {^expected, ^correlation} -> :ok
    after
      0 -> raise "missing activation reconciliation"
    end

    {:ok, [_, outcome]} = Audit.lookup(%{owner | scopes: ["journal.read"]}, correlation)

    %{"code" => "indeterminate", "recovery" => "restart", "approval_id" => ^approval} =
      outcome.metadata

    {:error, %{code: :approval_required}} = Dispatcher.dispatch(agent, op, "1", input, approval)
    input
  end

{:ok, %{result: preview}} = Dispatcher.dry_run(agent, op, "1", input)
{:ok, :approve} = Approvals.decide(owner, preview, :approve)

if phase in ["prepared", "published"] do
  [] = list["packages"]
  [_] = history["generations"]
  event = if phase == "prepared", do: :prepared, else: :published
  request = %{"input" => input, "approval" => preview.approval_id}

  :ok =
    :telemetry.attach(
      "stop",
      [:exos, :package, :activation, event],
      &RecoveryProbe.stop/4,
      {file, request}
    )

  Dispatcher.dispatch(agent, op, "1", input, preview.approval_id)
  raise "activation did not reach the requested interruption"
else
  "verify" = phase
  [_, _] = history["generations"]
  current = Path.join(config.state.root, "current")
  before = File.lstat!(current).inode

  {:ok, %{result: %{"change" => "unchanged", "generation" => id, "version" => version}}} =
    Dispatcher.dispatch(agent, op, "1", input, preview.approval_id)

  true = before == File.lstat!(current).inode
  true = list["generation"] == id and list["packages"] == ["lua=" <> version]
  {output, 0} = System.cmd(Path.join(current, "lua/bin/lua"), ["-v"], stderr_to_stdout: true)
  true = String.starts_with?(output, "Lua " <> version <> " ")
  IO.puts("Recovered #{system} lua=#{version} and confirmed unchanged retry")
end
