# The release launcher uses pinned store paths. The transient unit masks
# system shell paths and handlers run with no executable search path.
alias ExOS.{Dispatcher, Workspace}
alias ExOS.Capability.{Approvals, Registry}

{:ok, _} = Application.ensure_all_started(:exos)
System.put_env("PATH", "/nonexistent")
System.delete_env("SHELL")

for shell <- ~w(sh bash /bin/sh /run/current-system/sw/bin/bash) do
  nil = System.find_executable(shell)
end

root = Path.join(System.fetch_env!("EXOS_STATE_DIRECTORY"), "workspace")
File.mkdir!(root)
Application.put_env(:exos, Workspace.Resolver, %{"project" => root})
for handler <- [ExOS.Inspection.Host, Workspace.Write], do: :ok = Registry.register(handler)

caller = %{
  gateway: "local",
  principal: "agent",
  target: "vm",
  scopes: ~w(host.inspect workspace.write)
}

owner = %{caller | principal: "owner", scopes: ["approvals.decide"]}
resources = %{"workspace" => "project"}

Application.put_env(:exos, Dispatcher, %{
  {"local", "agent", "vm", "system.sample", "2"} => ["host.inspect"],
  {"local", "agent", "vm", "workspace.write", "1"} => [
    %{permissions: ["workspace.write"], resources: resources}
  ]
})

Application.put_env(:exos, Approvals, %{
  {"local", "owner", "vm", "workspace.write", "1"} => [
    %{permissions: owner.scopes, resources: resources}
  ]
})

{:ok, %{result: %{"service_state" => "running"}}} =
  Dispatcher.dispatch(caller, "system.sample", "2", %{})

bytes = <<0, 255>> <> "literal *.txt"
input = Map.merge(resources, %{"path" => "sample", "content_base64" => Base.encode64(bytes)})
{:ok, %{result: preview}} = Dispatcher.dry_run(caller, "workspace.write", "1", input)
{:ok, :approve} = Approvals.decide(owner, preview, :approve)
{:ok, _} = Dispatcher.dispatch(caller, "workspace.write", "1", input, preview.approval_id)
^bytes = File.read!(Path.join(root, "sample"))
