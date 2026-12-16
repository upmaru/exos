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

phase = System.fetch_env!("EXOS_TEST_PHASE")
workspace = Path.join(parent, "workspace")
revision = "72b1930baaa387ef03df18c020991b9ae2247b08"
:ok = Registry.register(ExOS.Inspection.Host)
:ok = Registry.register(ExOS.Workspace.Read)
Application.put_env(:exos, ExOS.Workspace.Resolver, %{"project" => workspace})

grants =
  Map.merge(grants, %{
    {"local", "agent", "vm", "system.sample", "2"} => ["host.inspect"],
    {"local", "agent", "vm", "workspace.read", "1"} => [
      %{permissions: ["workspace.read"], resources: %{"workspace" => "project"}}
    ]
  })

Application.put_env(:exos, Dispatcher, grants)

verify_checkout = fn key ->
  clone = %{caller | scopes: ["workspace.read"]}
  files = [{"demo/README.md", "ExOS offline fixture\n"}, {"demo/.git/HEAD", revision <> "\n"}]

  reads =
    for {path, _} <- files,
        do: {"workspace.read", "1", %{"workspace" => "project", "path" => path}}

  Preflight.allow([{"system.sample", "2", %{}} | reads])

  for {path, expected} <- files do
    read = %{"workspace" => "project", "path" => path}

    {:ok, %{result: %{"content_base64" => encoded}}} =
      Dispatcher.dispatch(clone, "workspace.read", "1", read)

    ^expected = Base.decode64!(encoded)

    %{"content_base64" => ^encoded} =
      Preflight.read(key, "workspace.read", read, "workspace.read")
  end

  %{
    "memory_total_bytes" => memory,
    "uptime_ms" => uptime,
    "beam_process_count" => count,
    "service_state" => "running"
  } = Preflight.read(key, "system.sample", %{}, "host.inspect")

  true = Enum.all?([memory, uptime, count], &(is_integer(&1) and &1 > 0))
  IO.puts("preflight verified Linux, BEAM and service measurements")
  Preflight.echo(key, caller, owner, phase)
end

clone = %{caller | scopes: ["git.clone", "workspace.read"]}

bind_clone = fn repo, grants ->
  bytes = File.read!(Path.join(repo, "fixture.bundle"))
  source = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  resources = Map.merge(resource, %{"source" => source, "workspace" => "project"})
  input = Map.put(resources, "destination", "demo")
  Application.put_env(:exos, ExOS.Git.Clone, %{{"vm", source} => bytes})
  :ok = Registry.register(ExOS.Git.Clone)

  Application.put_env(
    :exos,
    Dispatcher,
    Map.merge(grants, %{
      {"local", "agent", "vm", "git.clone", "1"} => [
        %{permissions: ["git.clone"], resources: resources}
      ]
    })
  )

  Application.put_env(
    :exos,
    Approvals,
    Map.put(decisions, {"local", "owner", "vm", "git.clone", "1"}, [
      %{permissions: owner.scopes, resources: resources}
    ])
  )

  input
end

case phase do
  "install" ->
    key = Preflight.start()
    :ok = Registry.register(ExOS.Package.Search)

    grants =
      Map.merge(grants, %{
        {"local", "agent", "vm", "package.search", "1"} => [
          %{permissions: ["package.search"], resources: resource}
        ]
      })

    Application.put_env(:exos, Dispatcher, grants)

    Preflight.check_enrollment(key)
    query = Map.put(resource, "query", "git")
    selection = Map.merge(resource, %{"name" => "git", "revision" => pin["rev"]})

    Preflight.allow([
      {"package.search", "1", query},
      {"package.plan", "1", selection}
    ])

    %{"names" => ["git"], "revision" => rev} =
      Preflight.read(key, "package.search", query, "package.search")

    true = rev == pin["rev"]
    plan = Preflight.read(key, "package.plan", selection, "package.plan")
    {:ok, %{result: ^plan}} = Dispatcher.dispatch(caller, "package.plan", "1", selection)
    %{"change" => "install", "approval_required" => true, "revision" => ^rev} = plan
    File.write!(checkpoint, plan["base_generation"])

    IO.puts(
      "preflight ExOS #{Application.spec(:exos, :vsn)} Elixir #{System.version()} OTP #{System.otp_release()}"
    )

    install = Map.put(selection, "plan_sha256", plan["plan_sha256"])
    Preflight.allow([{"package.install", "1", install}])
    Preflight.refused(key, "package.install", install)
    {:ok, %{generation: before}} = Package.snapshot(caller, resource)
    true = before == plan["base_generation"]
    IO.puts("preflight profile base #{before} bundle pin #{bundle_pin}")
    result = Preflight.approved(key, caller, owner, "package.install", "1", install)
    %{"name" => "git", "change" => "install", "version" => "2.54.0"} = result
    IO.puts("preflight signed package.install activated Git 2.54.0")
    hidden.()
    Application.put_env(:exos, Adapter, enabled)
    true = visible.() == result["generation"]

    # The trusted test constructs a repository outside the workspace. Only the
    # published bundle digest and destination are supplied to the dispatcher.
    git = Path.join(config.state.root, "current/git/bin/git")
    repo = Path.join(parent, "fixture")
    File.mkdir!(workspace)
    {_, 0} = System.cmd(git, ~w(init -q -b main) ++ [repo])
    File.write!(Path.join(repo, "README.md"), "ExOS offline fixture\n")
    {_, 0} = System.cmd(git, ~w(add README.md), cd: repo)

    {_, 0} =
      System.cmd(git, ~w(-c user.name=ExOS -c user.email=test@example.org commit -qm Fixture),
        cd: repo,
        env: [
          {"GIT_AUTHOR_DATE", "2000-01-01T00:00:00Z"},
          {"GIT_COMMITTER_DATE", "2000-01-01T00:00:00Z"}
        ]
      )

    {head, 0} = System.cmd(git, ~w(rev-parse HEAD), cd: repo)
    ^revision = String.trim(head)

    {_, 0} =
      System.cmd(git, ~w(bundle create --version=2 fixture.bundle refs/heads/main), cd: repo)

    input = bind_clone.(repo, grants)
    Preflight.allow([{"git.clone", "1", input}])
    Preflight.refused(key, "git.clone", input)
    [] = File.ls!(workspace)

    {:ok, %{results: [%{operation_id: "git.clone", usage: usage}]}} =
      Catalog.search(clone, %{"query" => "git.clone"})

    true = String.contains?(usage, "destination")

    other = %{clone | principal: "other"}
    {:ok, %{results: []}} = Catalog.search(other, %{"query" => "git.clone"})
    {:error, %{code: :unavailable}} = Dispatcher.dispatch(other, "git.clone", "1", input)

    for rejected <- [
          %{input | "source" => "ext::helper"},
          %{input | "source" => "https://example.org"},
          %{input | "workspace" => "other"}
        ] do
      {:error, %{code: :unavailable}} = Dispatcher.dry_run(clone, "git.clone", "1", rejected)
    end

    run_clone = fn request ->
      {:ok, %{result: preview}} = Dispatcher.dry_run(clone, "git.clone", "1", request)
      {:ok, :approve} = Approvals.decide(owner, preview, :approve)
      Dispatcher.dispatch(clone, "git.clone", "1", request, preview.approval_id)
    end

    {:error, %{code: :unavailable}} = run_clone.(%{input | "destination" => "../escape"})
    false = File.exists?(Path.join(parent, "escape"))
    [] = File.ls!(workspace)
    File.write!(Path.join(workspace, "existing"), "keep")
    {:error, %{code: :unavailable}} = run_clone.(%{input | "destination" => "existing"})
    "keep" = File.read!(Path.join(workspace, "existing"))

    # Withdraw the authorization between checkout and publication.
    context = %{
      target: "vm",
      correlation_id: ExOS.UUIDv7.generate(),
      current?: fn -> false end,
      package: %{root: config.state.root, executable: git}
    }

    {:error, :unavailable} = ExOS.Git.Clone.execute(context, input)
    false = File.exists?(Path.join(workspace, "demo"))
    false = File.exists?(Path.join(config.state.root, "clone-" <> context.correlation_id))

    # Inherited Git configuration must not influence the checkout.
    System.put_env("GIT_CONFIG_COUNT", "1")
    System.put_env("GIT_CONFIG_KEY_0", "protocol.file.allow")
    System.put_env("GIT_CONFIG_VALUE_0", "never")
    System.put_env("GIT_ALLOW_PROTOCOL", "https")

    %{"revision" => ^revision, "destination" => "demo"} =
      Preflight.approved(key, clone, owner, "git.clone", "1", input)

    {:error, %{code: :unavailable}} = run_clone.(input)

    IO.puts("preflight signed git.clone verified #{revision}")
    verify_checkout.(key)
    false = File.read!(Path.join(workspace, "demo/.git/config")) |> String.contains?(parent)
    Application.delete_env(:exos, ExOS.Git.Clone)
    {:ok, %{results: []}} = Catalog.search(clone, %{"query" => "git.clone"})
    [] = Preflight.discover(key, "git.clone", ["git.clone"])
    IO.puts("#{system} verified git.clone #{revision} at demo")
    IO.puts("preflight signed discovery hid withdrawn git.clone")
    IO.puts("preflight complete")

  "restart" ->
    Application.put_env(:exos, Adapter, enabled)
    visible.()

    if System.get_env("EXOS_TEST_CHANNEL") do
      key = Preflight.reconnect()
      Preflight.allow([{"git.version", "1", resource}])

      %{"version" => "2.54.0", "pin" => ^bundle_pin} =
        Preflight.read(key, "git.version", resource, "git.version")

      verify_checkout.(key)
      [] = Preflight.discover(key, "git.clone", ["git.clone"])
      Preflight.verify_audit(caller, owner, System.fetch_env!("EXOS_TEST_CLONE_ID"))
      IO.puts("preflight reboot complete")
    end

    Application.put_env(
      :exos,
      Dispatcher,
      Map.delete(grants, {"local", "agent", "vm", "git.version", "1"})
    )

    hidden.()
    Application.put_env(:exos, Dispatcher, grants)
    visible.()
    # Restore the same vetted bundle after checking withdrawal. Keep its
    # grants and bytes unchanged so only the generation gates the stale call.
    input = bind_clone.(Path.join(parent, "fixture"), grants)
    stale = %{input | "destination" => "stale"}

    {:ok, %{results: [%{operation_id: "git.clone"}]}} =
      Catalog.search(clone, %{"query" => "git.clone"})

    {:ok, %{result: preview}} = Dispatcher.dry_run(clone, "git.clone", "1", stale)
    {:ok, :approve} = Approvals.decide(owner, preview, :approve)
    original = File.read!(checkpoint)
    request = Map.merge(resource, %{"change" => "rollback", "selection" => original})
    {:ok, %{result: plan}} = Dispatcher.dispatch(caller, "package.preview", "1", request)

    %{"generation" => ^original} =
      write.(
        "package.rollback",
        Map.merge(resource, %{"generation" => original, "plan_sha256" => plan["plan_sha256"]})
      )

    hidden.()
    {:ok, %{results: []}} = Catalog.search(clone, %{"query" => "git.clone"})

    {:error, %{code: :approval_required}} =
      Dispatcher.dispatch(clone, "git.clone", "1", stale, preview.approval_id)

    false = File.exists?(Path.join(workspace, "stale"))
    IO.puts("preflight profile rolled back to #{original}, stale git.clone denied")
end
