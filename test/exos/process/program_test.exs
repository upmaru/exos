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
    provision_reader()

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
      binding = {caller.gateway, caller.principal, caller.target, id, "2"}
      grant = %{permissions: caller.scopes, resources: resources}
      Application.put_env(:exos, key, %{binding => [grant]})
    end

    Map.merge(resources, %{"directory" => "sub", "first" => "two words", "second" => "*.txt"})
  end

  defp approve(input, op \\ @op) do
    assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, op, "2", input)
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    plan.approval_id
  end

  defp run_approved(input), do: Dispatcher.dispatch(@caller, @op, "2", input, approve(input))

  test "a deadline can race a normal exit without converting the code into a signal" do
    assert {:ok, %{"reason" => "timeout", "exit_status" => 126, "signal" => 0}} =
             Program.decode_result(<<2, 126, 0, 0, 0::16>>)

    assert {:ok, %{"reason" => "timeout", "exit_status" => -1, "signal" => 9}} =
             Program.decode_result(<<2, 0, 9, 0, 0::16>>)

    assert {:error, :failed} = Program.decode_result(<<2, 126, 9, 0, 0::16>>)
  end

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
               Dispatcher.dry_run(@caller, @op, "2", Map.merge(input, extra))
    end

    for change <- [%{"workspace" => "private"}, %{"sha256" => String.duplicate("b", 64)}] do
      assert {:error, %{code: :unavailable}} =
               Dispatcher.dry_run(@caller, @op, "2", Map.merge(input, change))
    end

    assert {:error, %{code: :approval_required}} = Dispatcher.dispatch(@caller, @op, "2", input)
    assert {:error, %{code: :unavailable}} = Dispatcher.dry_run(@caller, @op, "1", input)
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

    defp compile_fixture(tmp, source, name) do
      path = Path.join(tmp, name)
      {_, 0} = System.cmd("cc", ["test/fixtures/process/" <> source, "-o", path])
      File.chmod!(path, 0o500)
      path
    end

    defp fixture(tmp) do
      path = compile_fixture(tmp, "argv.c", "exos-argv")
      input = pin(Reporter, path) |> Map.put("count", 3)
      {path, input}
    end

    test "only the exact plan can launch once with literal argv, pinned cwd and clean env", ctx do
      {_, input} = fixture(ctx.tmp_dir)
      sub = Path.join(ctx.root, "sub")
      File.write!(Path.join(sub, "match.txt"), "match")
      approval = approve(input)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @op, "2", %{input | "directory" => "."}, approval)

      outcome = Dispatcher.dispatch(@caller, @op, "2", input, approval)

      if String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
        assert {:error, %{code: :unavailable}} = outcome
      else
        assert {:ok, %{result: %{"stdout_base64" => encoded}}} = outcome

        assert :binary.split(Base.decode64!(encoded), <<0>>, [:global]) ==
                 [sub, "--count", "3", "two words", "*.txt", "LANG=C", "LC_ALL=C", ""]
      end

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @op, "2", input, approval)
    end

    unless String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
      test "separates binary streams and distinguishes exit 126, launch failure and signals",
           ctx do
        {path, input} = fixture(ctx.tmp_dir)
        assert {:ok, %{result: result}} = run_approved(%{input | "first" => "fail"})

        assert result == %{
                 "reason" => "exited",
                 "exit_status" => 126,
                 "signal" => 0,
                 "stdout_base64" => Base.encode64("partial"),
                 "stderr_base64" => Base.encode64("diagnostic"),
                 "stdout_truncated" => false,
                 "stderr_truncated" => false
               }

        assert {:ok, %{result: %{"reason" => "signalled", "exit_status" => -1, "signal" => 15}}} =
                 run_approved(%{input | "first" => "signal"})

        File.chmod!(path, 0o400)
        assert {:error, %{code: :unavailable}} = run_approved(input)
      end

      test "drains excess stderr while retaining an exact-limit binary stdout", ctx do
        {_, input} = fixture(ctx.tmp_dir)
        assert {:ok, %{result: result}} = run_approved(%{input | "first" => "flood"})
        assert result["exit_status"] == 0
        assert result["stderr_truncated"]
        refute result["stdout_truncated"]
        assert Base.decode64!(result["stdout_base64"]) == :binary.copy(<<0>>, 3072)
        assert Base.decode64!(result["stderr_base64"]) == :binary.copy(<<255>>, 3072)

        assert {:ok, %{result: both}} =
                 run_approved(%{input | "first" => "flood", "second" => "both"})

        assert both == %{result | "stdout_truncated" => true}
      end

      test "the host sets the child CPU, memory, descriptor, file and core budgets", ctx do
        {_, input} = fixture(ctx.tmp_dir)
        assert {:ok, %{result: result}} = run_approved(%{input | "first" => "limits"})

        assert Base.decode64!(result["stdout_base64"]) ==
                 "1/2\n134217728/134217728\n64/64\n1048576/1048576\n0/0\n"
      end

      test "losing the Port owner cleans up the tree before the native deadline", ctx do
        {_, input} = fixture(ctx.tmp_dir)
        path = Path.join(ctx.root, "sub/pids")

        task =
          Task.async(fn ->
            Reporter.execute(%{}, %{input | "first" => "tree", "second" => "cancel"})
          end)

        assert eventually(fn ->
                 case File.read(path) do
                   {:ok, data} -> length(String.split(data)) == 3
                   _ -> false
                 end
               end)

        pids = path |> File.read!() |> String.split()
        assert Enum.all?(pids, &File.exists?("/proc/" <> &1))
        Task.shutdown(task, :brutal_kill)
        assert eventually(fn -> Enum.all?(pids, &(not File.exists?("/proc/" <> &1))) end)
      end

      defp eventually(check, tries \\ 80)
      defp eventually(check, 0), do: check.()

      defp eventually(check, tries) do
        if check.() do
          true
        else
          Process.sleep(10)
          eventually(check, tries - 1)
        end
      end

      test "reaps the whole detached tree before returning on exit, resource limits and timeout",
           ctx do
        {_, input} = fixture(ctx.tmp_dir)

        for {mode, reason, status, signal} <- [
              {"exit", "exited", 0, 0},
              {"file", "file_size_limit", -1, 25},
              {"cpu", "cpu_limit", -1, 24},
              {"timeout", "timeout", -1, 9}
            ] do
          assert {:ok, %{result: result}} =
                   run_approved(%{input | "first" => "tree", "second" => mode})

          assert result["reason"] == reason
          assert result["exit_status"] == status
          assert result["signal"] == signal
          pids = result["stdout_base64"] |> Base.decode64!() |> String.split()
          assert length(Enum.uniq(pids)) == 3
          for pid <- pids, do: refute(File.exists?("/proc/" <> pid))
        end
      end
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
      ^path = compile_fixture(ctx.tmp_dir, "echo.c", "exos-argv")

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, @op, "2", input, approval)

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

    test "the shipped echo binding accepts the workspace root", %{root: root, tmp_dir: tmp} do
      # The binding requires a standalone executable. A distro may ship
      # /usr/bin/echo as a symlink to a multi-call utility.
      path = compile_fixture(tmp, "echo.c", "echo")
      input = pin(Echo, path) |> Map.put("directory", ".")
      File.write!(Path.join(root, "match.txt"), "")

      outcome =
        Dispatcher.dispatch(@caller, "process.echo", "2", input, approve(input, "process.echo"))

      if String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
        assert {:error, %{code: :unavailable}} = outcome
      else
        assert {:ok,
                %{
                  result: %{"exit_status" => 0, "stderr_base64" => "", "stdout_base64" => encoded}
                }} = outcome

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
