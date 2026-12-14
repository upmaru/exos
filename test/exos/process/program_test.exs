defmodule ExOS.Process.ProgramTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Approvals, Registry}
  alias ExOS.Dispatcher
  alias ExOS.Process.{Echo, Program}
  alias ExOS.Workspace.Resolver

  defmodule Reporter do
    use ExOS.Process.Program,
      operation: "process.report",
      executable: "exos-argv",
      argv: [fixed: "--count", integer: "count", literal: "first", literal: "second"]
  end

  @moduletag :tmp_dir
  @caller %{
    gateway: "local",
    principal: "worker",
    target: "pi",
    scopes: ["process.report", "process.echo"]
  }
  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}
  @op "process.report"

  setup %{tmp_dir: tmp} do
    previous =
      for key <- [Resolver, Dispatcher, Approvals, Reporter, Echo],
          do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for id <- @caller.scopes, do: Registry.withdraw(id)

      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end

      File.rm_rf!(tmp)
    end)

    root = Path.join(tmp, "workspace")
    File.mkdir_p!(Path.join(root, "sub"))
    Application.put_env(:exos, Resolver, %{"project" => root})
    :ok = Registry.register(Reporter)
    :ok = Registry.register(Echo)
    %{root: root}
  end

  defp install(module, path, sha) do
    Application.put_env(:exos, module, %{path: path, sha256: sha})
    resources = %{"workspace" => "project", "sha256" => sha}
    id = module.descriptor().operation_id

    for {key, caller} <- [{Dispatcher, @caller}, {Approvals, @owner}] do
      binding = {caller.gateway, caller.principal, caller.target, id, "1"}
      grant = %{permissions: caller.scopes, resources: resources}
      Application.put_env(:exos, key, %{binding => [grant]})
    end

    Map.merge(resources, %{"directory" => "sub", "first" => "two words", "second" => "*.txt"})
  end

  defp approve(input, op \\ @op) do
    assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, op, "1", input)
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    plan.approval_id
  end

  defp run_approved(input), do: Dispatcher.dispatch(@caller, @op, "1", input, approve(input))

  test "typed, closed inputs and both resources are required even to request approval" do
    input = install(Reporter, "/opt/exos-argv", String.duplicate("a", 64)) |> Map.put("count", 3)

    for extra <- [
          %{"count" => "3"},
          %{"first" => 1},
          %{"argv" => []},
          %{"env" => %{}},
          %{"path" => "/bin/sh"},
          %{"second" => String.duplicate("x", 256)}
        ] do
      assert {:error, %{code: :invalid_input}} =
               Dispatcher.dry_run(@caller, @op, "1", Map.merge(input, extra))
    end

    for change <- [%{"workspace" => "private"}, %{"sha256" => String.duplicate("b", 64)}] do
      assert {:error, %{code: :unavailable}} =
               Dispatcher.dry_run(@caller, @op, "1", Map.merge(input, change))
    end

    assert {:error, %{code: :approval_required}} = Dispatcher.dispatch(@caller, @op, "1", input)
    refute inspect(Reporter.descriptor()) =~ "/opt/"
  end

  test "shells, interpreters, launchers and unrestricted Git have no program template" do
    for name <- ~w(sh bash python3 env xargs busybox git) do
      assert_raise FunctionClauseError, fn ->
        Program.descriptor(%{operation: @op, executable: name, argv: [literal: "command"]})
      end

      input =
        install(Reporter, "/usr/bin/" <> name, String.duplicate("a", 64)) |> Map.put("count", 1)

      assert {:error, %{code: :unavailable}} = run_approved(input)
    end
  end

  if :os.type() == {:unix, :linux} do
    defp pin(module, path) do
      sha = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
      install(module, path, sha)
    end

    defp fixture(tmp) do
      path = Path.join(tmp, "exos-argv")
      {_, 0} = System.cmd("cc", ["test/fixtures/process/argv.c", "-o", path])
      File.chmod!(path, 0o500)
      input = pin(Reporter, path) |> Map.put("count", 3)
      {path, input}
    end

    test "only the exact plan can launch once with literal argv, pinned cwd and clean env", ctx do
      {_, input} = fixture(ctx.tmp_dir)
      sub = Path.join(ctx.root, "sub")
      File.write!(Path.join(sub, "match.txt"), "match")
      approval = approve(input)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @op, "1", %{input | "directory" => "."}, approval)

      outcome = Dispatcher.dispatch(@caller, @op, "1", input, approval)

      if String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
        assert {:error, %{code: :unavailable}} = outcome
      else
        assert {:ok, %{result: %{"stdout_base64" => encoded}}} = outcome

        assert :binary.split(Base.decode64!(encoded), <<0>>, [:global]) ==
                 [sub, "--count", "3", "two words", "*.txt", "LANG=C", "LC_ALL=C", ""]
      end

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @op, "1", input, approval)
    end

    test "rejects additional options, NUL, negative numbers and out-of-scope directories", ctx do
      {_, input} = fixture(ctx.tmp_dir)
      File.ln_s!(ctx.tmp_dir, Path.join(ctx.root, "link"))
      File.write!(Path.join(ctx.root, "regular"), "data")

      for value <- ["--help", "-c", "-e", "x\0--help"] do
        assert {:error, %{code: :unavailable}} = run_approved(%{input | "first" => value})
      end

      assert {:error, %{code: :unavailable}} = run_approved(%{input | "count" => -1})

      for path <- [ctx.tmp_dir, "../", "sub/..", "link", "regular", "sub\0/x"] do
        assert {:error, %{code: :unavailable}} = run_approved(%{input | "directory" => path})
      end
    end

    test "rejects changed bytes, a symlink, a script and a writable installation", ctx do
      {path, input} = fixture(ctx.tmp_dir)
      approval = approve(input)
      File.rename!(path, path <> ".old")
      File.cp!("/usr/bin/echo", path)
      File.chmod!(path, 0o500)

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, @op, "1", input, approval)

      File.rm!(path)
      File.ln_s!(path <> ".old", path)
      assert {:error, %{code: :unavailable}} = run_approved(input)
      File.rm!(path)
      File.write!(path, "#!/bin/sh\nexit 0\n")
      File.chmod!(path, 0o500)
      script = pin(Reporter, path) |> Map.put("count", 1)
      assert {:error, %{code: :unavailable}} = run_approved(script)

      File.rename!(path <> ".old", path)
      File.chmod!(path, 0o700)
      writable = pin(Reporter, path) |> Map.put("count", 1)
      assert {:error, %{code: :unavailable}} = run_approved(writable)
    end

    test "the shipped echo binding accepts the workspace root", %{root: root} do
      input = pin(Echo, "/usr/bin/echo") |> Map.put("directory", ".")
      File.write!(Path.join(root, "match.txt"), "")

      outcome =
        Dispatcher.dispatch(@caller, "process.echo", "1", input, approve(input, "process.echo"))

      if String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
        assert {:error, %{code: :unavailable}} = outcome
      else
        assert {:ok, %{result: %{"stdout_base64" => encoded}}} = outcome
        assert Base.decode64!(encoded) == "two words *.txt\n"
      end
    end
  else
    test "unsupported hosts fail closed" do
      input =
        install(Reporter, "/opt/exos-argv", String.duplicate("a", 64)) |> Map.put("count", 1)

      assert {:error, %{code: :unavailable}} = run_approved(input)
    end
  end
end
