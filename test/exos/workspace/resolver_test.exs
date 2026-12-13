defmodule ExOS.Workspace.ResolverTest do
  use ExUnit.Case, async: false

  alias ExOS.Workspace.Resolver

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    on_exit(fn -> File.rm_rf!(tmp) end)
    root = Path.join(tmp, "workspace")
    outside = Path.join(tmp, "credentials")
    sentinel = Path.join(outside, "token")
    File.mkdir_p!(Path.join(root, "dir"))
    File.mkdir!(outside)
    File.write!(sentinel, "protected")
    File.write!(Path.join(root, "dir/token"), "inside")
    File.write!(Path.join(root, "dir/out"), "empty")
    old = Application.fetch_env(:exos, Resolver)

    Application.put_env(:exos, Resolver, %{
      "project" => root,
      "bad" => "/",
      "alias" => root <> "-link"
    })

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:exos, Resolver, value)
        :error -> Application.delete_env(:exos, Resolver)
      end
    end)

    %{root: root, sentinel: sentinel, outside: outside}
  end

  test "requires an operator binding and at least one endpoint", %{root: root} do
    for id <- ["bad", "unknown", root, nil] do
      assert {:error, :denied} = Resolver.resolve(id, "dir/token")
    end

    assert {:error, :invalid_path} = Resolver.resolve("project", nil)
  end

  test "rejects ambiguous, absolute, excessive and traversing paths on either side", ctx do
    for path <- [
          ctx.sentinel,
          "../credentials/token",
          "dir/../token",
          ".",
          "./dir",
          "",
          "dir//out",
          "dir/",
          "dir\0/token",
          false,
          String.duplicate("a", 256),
          String.duplicate("d/", 2048) <> "out"
        ] do
      assert {:error, :invalid_path} = Resolver.resolve("project", path, "dir/out")
      assert {:error, :invalid_path} = Resolver.resolve("project", "dir/token", path)
    end

    assert File.read!(ctx.sentinel) == "protected"
  end

  if :os.type() == {:unix, :linux} do
    test "reports actual objects and identifies a missing leaf by its existing parent", ctx do
      token = File.stat!(Path.join(ctx.root, "dir/token")).inode
      out = File.stat!(Path.join(ctx.root, "dir/out")).inode
      dir = File.stat!(Path.join(ctx.root, "dir")).inode

      assert {:ok,
              %{
                source: %{kind: :regular, inode: ^token},
                destination: %{kind: :regular, inode: ^out}
              }} =
               Resolver.resolve("project", "dir/token", "dir/out")

      assert {:ok,
              %{
                source: %{kind: :directory, inode: ^dir},
                destination: %{kind: :missing, inode: ^dir}
              }} =
               Resolver.resolve("project", "dir", "dir/new")

      assert {:ok, %{source: nil, destination: %{kind: :missing}}} =
               Resolver.resolve("project", nil, "new")

      assert {:error, :not_found} = Resolver.resolve("project", "absent")
      assert {:error, :not_found} = Resolver.resolve("project", "dir/token", "absent/file")
      refute File.exists?(Path.join(ctx.root, "dir/new"))
    end

    test "denies symlinked roots, parents, leaves, hard links and special files", ctx do
      File.ln_s!(ctx.root, ctx.root <> "-link")
      assert {:error, :denied} = Resolver.resolve("alias", "dir/token")
      File.ln_s!(ctx.outside, Path.join(ctx.root, "redirect"))
      File.ln_s!(ctx.sentinel, Path.join(ctx.root, "leaf"))
      File.ln_s!("dir/token", Path.join(ctx.root, "internal"))
      File.ln!(ctx.sentinel, Path.join(ctx.root, "hard"))
      assert {"", 0} = System.cmd("mkfifo", [Path.join(ctx.root, "pipe")])

      for path <- ["redirect/token", "redirect/new", "leaf", "internal", "hard", "pipe"] do
        assert {:error, :denied} = Resolver.resolve("project", path, "dir/out")
        assert {:error, :denied} = Resolver.resolve("project", "dir/token", path)
      end

      assert File.read!(ctx.sentinel) == "protected"
      refute File.exists?(Path.join(ctx.outside, "new"))
    end

    test "swapping a parent during resolution never returns the outside inode", ctx do
      dir = Path.join(ctx.root, "dir")
      inode = File.stat!(Path.join(dir, "token")).inode
      worker = Task.async(fn -> swap(dir, ctx.outside) end)

      try do
        for _ <- 1..64 do
          case Resolver.resolve("project", "dir/token", "dir/token") do
            {:ok, %{source: %{inode: ^inode}, destination: %{inode: ^inode, kind: :regular}}} ->
              :ok

            {:ok, %{source: %{inode: ^inode}, destination: %{kind: :missing}}} ->
              :ok

            {:error, reason} ->
              assert reason in [:denied, :not_found]
          end
        end
      after
        send(worker.pid, :stop)
        assert Task.await(worker) > 0
      end

      assert File.read!(ctx.sentinel) == "protected"
    end

    test "descriptor I/O after a deterministic path switch stays on the original objects", ctx do
      output = Path.join(ctx.outside, "out")
      File.write!(output, "protected output")
      probe = Path.join(ctx.tmp_dir, "probe")
      args = ~w(-Wall -Wextra -Werror -Ic_src test/exos/workspace/probe.c -o) ++ [probe]
      assert {_, 0} = System.cmd("cc", args, stderr_to_stdout: true)
      assert {"", 0} = System.cmd(probe, [ctx.root, ctx.outside])
      assert File.read!(Path.join(ctx.root, "saved/out")) == "inside"
      assert File.read!(ctx.sentinel) == "protected"
      assert File.read!(output) == "protected output"
    end

    defp swap(dir, outside, count \\ 0) do
      File.rename!(dir, dir <> "-saved")
      File.ln_s!(outside, dir)
      File.rm!(dir)
      File.rename!(dir <> "-saved", dir)

      receive do
        :stop -> count + 1
      after
        0 -> swap(dir, outside, count + 1)
      end
    end
  else
    test "does not fall back to path-based operations on other hosts" do
      assert {:error, :unavailable} = Resolver.resolve("project", "dir/token")
    end
  end
end
