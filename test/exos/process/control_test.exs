defmodule ExOS.Process.ControlTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Approvals, Registry}
  alias ExOS.Dispatcher
  alias ExOS.Process.Control
  alias ExOS.Workspace.Resolver

  defmodule Fixture do
    use ExOS.Process.Program,
      operation: "process.fixture",
      executable: "exos-argv",
      argv: [fixed: "--count", integer: "count", literal: "first", literal: "second"]
  end

  @moduletag :tmp_dir
  @launch "process.fixture"
  @stop "process.terminate"
  @ops [@launch, @stop, "process.list", "process.inspect"]
  @caller %{gateway: "local", principal: "worker", target: "pi", scopes: @ops}
  @other %{@caller | principal: "other"}
  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}
  @resources %{"workspace" => "project", "sha256" => String.duplicate("a", 64)}

  setup %{tmp_dir: tmp} do
    provision_reader()

    previous =
      for key <- [Resolver, Dispatcher, Approvals, Fixture],
          do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for op <- @ops, do: Registry.withdraw(op)

      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end

      File.rm_rf!(tmp)
    end)

    for module <- [Fixture | Control.modules()], do: :ok = Registry.register(module)
    File.mkdir!(Path.join(tmp, "project"))
    Application.put_env(:exos, Resolver, %{"project" => Path.join(tmp, "project")})
    grants(@resources)
  end

  defp grants(resources) do
    for {key, callers, operations} <- [
          {Dispatcher,
           [@caller, @other, %{@caller | gateway: "remote"}, %{@caller | target: "vm"}], @ops},
          {Approvals, [@owner, %{@owner | target: "vm"}], [@launch, @stop]}
        ] do
      rules =
        for caller <- callers, op <- operations, into: %{} do
          version = version(op)
          grant = %{permissions: caller.scopes, resources: resources}
          {{caller.gateway, caller.principal, caller.target, op, version}, [grant]}
        end

      Application.put_env(:exos, key, rules)
    end

    :ok
  end

  defp version(@launch), do: "2"
  defp version(_), do: "1"

  defp approve(caller, op, version, input) do
    assert {:ok, %{result: plan}} = Dispatcher.dry_run(caller, op, version, input)
    assert {:ok, :approve} = Approvals.decide(%{@owner | target: caller.target}, plan, :approve)
    plan.approval_id
  end

  defp stop(caller, input) do
    id = approve(caller, @stop, "1", input)
    Dispatcher.dispatch(caller, @stop, "1", input, id)
  end

  defp list(caller, resources) do
    assert {:ok, %{result: %{"handles" => handles, "truncated" => false}}} =
             Dispatcher.dispatch(caller, "process.list", "1", resources)

    handles
  end

  test "no implicit process grants and no host PID or signal addressing" do
    assert [] == list(@caller, @resources)

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(%{@caller | scopes: [@launch]}, "process.list", "1", @resources)

    for change <- [%{"workspace" => "other"}, %{"sha256" => String.duplicate("b", 64)}] do
      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "process.list", "1", Map.merge(@resources, change))
    end

    service = Process.whereis(ExOS.Supervisor)
    input = Map.put(@resources, "handle", System.pid())

    assert {:error, %{code: :not_found}} =
             Dispatcher.dispatch(@caller, "process.inspect", "1", input)

    assert {:error, %{code: :not_found}} = stop(@caller, input)

    for extra <- [%{"pid" => 1}, %{"signal" => 9}] do
      assert {:error, %{code: :invalid_input}} =
               Dispatcher.dry_run(@caller, @stop, "1", Map.merge(input, extra))
    end

    assert Process.alive?(service)
    assert Process.whereis(ExOS.Supervisor) == service
  end

  if :os.type() == {:unix, :linux} and
       not String.contains?(File.read!("/proc/self/status"), "Uid:\t0\t") do
    defp pin(tmp) do
      path = Path.join(tmp, "exos-argv")
      {_, 0} = System.cmd("cc", ["test/fixtures/process/argv.c", "-o", path])
      File.chmod!(path, 0o500)
      sha = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
      Application.put_env(:exos, Fixture, %{path: path, sha256: sha})
      resources = %{@resources | "sha256" => sha}
      grants(resources)
      resources
    end

    defp launch(tmp, resources, directory) do
      path = Path.join([tmp, "project", directory])
      File.mkdir!(path)

      input =
        Map.merge(resources, %{
          "directory" => directory,
          "count" => 3,
          "first" => "tree",
          "second" => "cancel"
        })

      id = approve(@caller, @launch, "2", input)
      task = Task.async(fn -> Dispatcher.dispatch(@caller, @launch, "2", input, id) end)
      wait_ready(Path.join(path, "pids"), 100)
      [handle] = list(@caller, resources)
      {task, Map.put(resources, "handle", handle)}
    end

    defp wait_ready(_, 0), do: flunk("fixture never started")

    defp wait_ready(path, retries) do
      unless File.exists?(path) do
        Process.sleep(10)
        wait_ready(path, retries - 1)
      end
    end

    defp verify_exit(task, %{"handle" => handle}) do
      assert {:ok, %{correlation_id: ^handle, result: result}} = Task.await(task)
      assert %{"reason" => "signalled", "signal" => 9, "exit_status" => -1} = result
      pids = result["stdout_base64"] |> Base.decode64!() |> String.split()
      assert length(pids) == 3
      for pid <- pids, do: refute(File.exists?("/proc/" <> pid))
    end

    test "inspection and approved termination are scoped to the launching identity", %{
      tmp_dir: tmp
    } do
      resources = pin(tmp)
      {task, input} = launch(tmp, resources, "first")

      for caller <- [@other, %{@caller | target: "vm"}, %{@caller | gateway: "remote"}] do
        assert list(caller, resources) == []

        assert {:error, %{code: :not_found}} =
                 Dispatcher.dispatch(caller, "process.inspect", "1", input)

        assert {:error, %{code: :not_found}} = stop(caller, input)
      end

      for resources <- [
            %{resources | "workspace" => "other"},
            %{resources | "sha256" => String.duplicate("f", 64)}
          ] do
        grants(resources)
        assert list(@caller, resources) == []
        swapped = Map.merge(input, resources)

        assert {:error, %{code: :not_found}} =
                 Dispatcher.dispatch(@caller, "process.inspect", "1", swapped)

        assert {:error, %{code: :not_found}} = stop(@caller, swapped)
      end

      grants(resources)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @stop, "1", input)

      assert {:ok, %{result: sample}} =
               Dispatcher.dispatch(@caller, "process.inspect", "1", input)

      assert sample["handle"] == input["handle"]
      assert sample["elapsed_ms"] >= 0
      assert sample["cpu_us"] > 0
      assert sample["resident_bytes"] > 0
      assert {:ok, %{result: %{"terminated" => true, "handle" => handle}}} = stop(@caller, input)
      assert input["handle"] == handle
      verify_exit(task, input)
      assert [] == list(@caller, resources)
    end

    test "a stale handle and its outstanding approval cannot reach a replacement", %{tmp_dir: tmp} do
      resources = pin(tmp)
      {first, old} = launch(tmp, resources, "first")
      stale = approve(@caller, @stop, "1", old)
      assert {:ok, _} = stop(@caller, old)
      verify_exit(first, old)
      {second, new} = launch(tmp, resources, "second")
      refute old["handle"] == new["handle"]

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, @stop, "1", new, stale)

      assert {:error, %{code: :not_found}} = Dispatcher.dispatch(@caller, @stop, "1", old, stale)

      assert {:error, %{code: :not_found}} =
               Dispatcher.dispatch(@caller, "process.inspect", "1", old)

      assert list(@caller, resources) == [new["handle"]]
      assert {:ok, _} = stop(@caller, new)
      verify_exit(second, new)
    end
  end
end
