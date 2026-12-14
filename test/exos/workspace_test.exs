defmodule ExOS.WorkspaceTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Approvals, Registry, Schema}
  alias ExOS.{Catalog, Dispatcher, Workspace}
  alias ExOS.Workspace.Resolver

  @moduletag :tmp_dir
  @reads ~w(workspace.list workspace.metadata workspace.read)
  @writes ~w(workspace.write workspace.mkdir workspace.chmod)
  @caller %{gateway: "local", principal: "worker", target: "pi", scopes: @reads ++ @writes}
  @reader %{@caller | scopes: @reads}
  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "workspace")
    File.mkdir!(root)

    previous =
      for key <- [Resolver, Dispatcher, Approvals], do: {key, Application.fetch_env(:exos, key)}

    on_exit(fn ->
      for id <- @reads ++ @writes, do: Registry.withdraw(id)

      for {key, value} <- previous do
        case value do
          {:ok, prior} -> Application.put_env(:exos, key, prior)
          :error -> Application.delete_env(:exos, key)
        end
      end

      File.rm_rf!(tmp)
    end)

    for module <- Workspace.modules(), do: :ok = Registry.register(module)
    Application.put_env(:exos, Resolver, %{"project" => root})
    Application.put_env(:exos, Dispatcher, grants(@caller, @caller.scopes))
    Application.put_env(:exos, Approvals, grants(@owner, @writes))
    %{root: root}
  end

  defp grants(caller, ids) do
    for id <- ids, into: %{} do
      key = {caller.gateway, caller.principal, caller.target, id, "1"}
      permissions = if caller == @owner, do: caller.scopes, else: [id]
      {key, [%{permissions: permissions, resources: %{"workspace" => "project"}}]}
    end
  end

  defp input(path, extra \\ %{}),
    do: Map.merge(%{"workspace" => "project", "path" => path}, extra)

  test "catalog exposes only the granted operations and bounded listing schema" do
    assert {:ok, %{operations: operations}} = Catalog.list(@reader)
    assert Enum.map(operations, & &1.operation_id) == @reads
    assert {:ok, %{results: [list]}} = Catalog.search(@reader, %{"query" => "workspace.list"})
    schema = list.result_schema
    assert Schema.valid?(schema, :result)
    refute Schema.valid?(schema)
    refute Schema.valid?(put_in(schema, ["properties", "entries", "maxItems"], 33), :result)

    refute Schema.valid?(
             put_in(schema, ["properties", "entries", "items", "maxLength"], 256),
             :result
           )

    refute Schema.valid?(put_in(schema, ["properties", "entries", "uniqueItems"], true), :result)

    for invalid <- [List.duplicate("a", 33), [1], [String.duplicate("a", 256)], [[1]], "a"] do
      refute Schema.accepts?(schema, %{"entries" => invalid, "truncated" => false})
    end
  end

  test "read-only scopes and host grants independently deny all mutations", %{root: root} do
    file = Path.join(root, "notes")
    File.write!(file, "original")
    initial = File.stat!(file).mode

    for {caller, grants} <- [{@reader, @caller.scopes}, {@caller, @reads}] do
      Application.put_env(:exos, Dispatcher, grants(@caller, grants))

      for {id, args} <- [
            {"workspace.write", input("notes", %{"content_base64" => "QQ=="})},
            {"workspace.chmod", input("notes", %{"mode" => "0400"})},
            {"workspace.mkdir", input("other")}
          ] do
        assert {:error, %{code: :unavailable}} = Dispatcher.dry_run(caller, id, "1", args)
        assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(caller, id, "1", args)
      end
    end

    assert File.read!(file) == "original"
    assert File.stat!(file).mode == initial
    refute File.exists?(Path.join(root, "other"))

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(
               @reader,
               "workspace.read",
               "1",
               input("notes", %{"workspace" => "other"})
             )
  end

  if :os.type() == {:unix, :linux} do
    defp read(action, path) do
      Dispatcher.dispatch(@reader, "workspace." <> action, "1", input(path))
    end

    defp approve(id, args) do
      assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, id, "1", args)
      assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
      plan.approval_id
    end

    defp change(action, path, extra \\ %{}) do
      id = "workspace." <> action
      args = input(path, extra)
      Dispatcher.dispatch(@caller, id, "1", args, approve(id, args))
    end

    defp write(path, bytes),
      do: change("write", path, %{"content_base64" => Base.encode64(bytes)})

    test "approved operations round trip binary data and owner-only modes", %{root: root} do
      assert {:ok, %{result: %{"created" => true}}} = change("mkdir", "src")
      assert {:ok, %{result: %{"entries" => ["src"], "truncated" => false}}} = read("list", ".")
      assert {:ok, %{result: %{"entries" => []}}} = read("list", "src")
      name = "two words *.txt"
      path = "src/" <> name
      data = :binary.copy(<<0, 255, 128>>, 1024)
      encoded = Base.encode64(data)
      assert {:ok, %{result: %{"bytes" => 3072}}} = write(path, data)
      assert {:ok, %{result: %{"content_base64" => ^encoded}}} = read("read", path)
      assert {:ok, %{result: %{"entries" => [^name]}}} = read("list", "src")

      assert {:ok, %{result: %{"bytes" => 1}}} = write(path, "a")
      assert File.read!(Path.join(root, path)) == "a"
      assert {:ok, %{result: %{"bytes" => 0}}} = write(path, "")
      assert {:ok, %{result: %{"content_base64" => ""}}} = read("read", path)

      for {target, type, mode} <- [
            {path, "regular", "0400"},
            {path, "regular", "0600"},
            {"src", "directory", "0500"},
            {"src", "directory", "0700"}
          ] do
        assert {:ok, %{result: %{"mode" => ^mode}}} = change("chmod", target, %{"mode" => mode})
        assert {:ok, %{result: %{"type" => ^type, "mode" => ^mode}}} = read("metadata", target)
      end
    end

    test "an approved chmod restores an unreadable service-owned file", %{root: root} do
      file = Path.join(root, "private")
      File.write!(file, "restore")
      File.chmod!(file, 0)

      # Linux CI runs unprivileged. Root may have CAP_DAC_OVERRIDE locally.
      if File.stat!(file).uid != 0 do
        assert {:error, :eacces} = File.read(file)
      end

      assert {:ok, %{result: %{"mode" => "0600"}}} =
               change("chmod", "private", %{"mode" => "0600"})

      assert {:ok, %{result: %{"mode" => "0600"}}} = read("metadata", "private")
      assert File.read!(file) == "restore"
    end

    test "approval binds one write to its path and bytes, which stay out of the journal", ctx do
      id = "workspace.write"
      data = Base.encode64("sensitive bytes")
      args = input("private-name", %{"content_base64" => data})
      file = Path.join(ctx.root, "private-name")
      assert {:error, %{code: :approval_required}} = Dispatcher.dispatch(@caller, id, "1", args)
      approval = approve(id, args)
      refute File.exists?(file)

      for changed <- [%{args | "path" => "other"}, %{args | "content_base64" => ""}] do
        assert {:error, %{code: :approval_required}} =
                 Dispatcher.dispatch(@caller, id, "1", changed, approval)
      end

      refute File.exists?(file)
      assert {:ok, _} = Dispatcher.dispatch(@caller, id, "1", args, approval)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, id, "1", args, approval)

      assert File.read!(file) == "sensitive bytes"
      assert {:ok, _} = read("read", "private-name")

      for entry <- Repo.all(ExOS.Journal.Entry) do
        refute String.contains?(entry.metadata, ["private-name", data, "sensitive bytes"])
      end
    end

    test "limits listings, rejects oversized files, invalid payloads and disallowed modes", ctx do
      for i <- 1..33, do: File.write!(Path.join(ctx.root, Integer.to_string(i)), "")
      assert {:ok, %{result: %{"entries" => entries, "truncated" => true}}} = read("list", ".")
      assert length(entries) == 32
      large = :binary.copy("x", 3073)
      file = Path.join(ctx.root, "1")
      File.write!(file, large)
      assert {:error, %{code: :limit_exceeded}} = read("read", "1")

      assert {:error, %{code: :invalid_input}} =
               Dispatcher.dry_run(
                 @caller,
                 "workspace.write",
                 "1",
                 input("1", %{"content_base64" => Base.encode64(large)})
               )

      assert {:error, %{code: :unavailable}} = change("write", "1", %{"content_base64" => "!!!!"})

      for mode <- ["0777", "4600", "0700", "0000"] do
        assert {:error, %{code: :unavailable}} = change("chmod", "1", %{"mode" => mode})
      end

      assert File.read!(file) == large
      assert {:error, %{code: :not_found}} = read("read", "missing")
      assert {:error, %{code: :not_found}} = write("missing/child", "x")
      assert {:error, %{code: :unavailable}} = change("mkdir", "1")
      assert {:error, %{code: :unavailable}} = read("list", "1")
      assert {:error, %{code: :unavailable}} = change("chmod", ".", %{"mode" => "0500"})
    end

    test "a switched parent and hard-linked leaf cannot disclose or change a sentinel", ctx do
      dir = Path.join(ctx.root, "dir")
      File.mkdir!(dir)
      path = "dir/secret"
      args = input(path, %{"content_base64" => "WA=="})
      approval = approve("workspace.write", args)
      sentinel = Path.join(ctx.tmp_dir, "secret")
      File.write!(sentinel, "protected")
      mode = File.stat!(sentinel).mode
      File.rename!(dir, dir <> "-saved")
      File.ln_s!(ctx.tmp_dir, dir)
      File.ln!(sentinel, Path.join(ctx.root, "alias"))

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, "workspace.write", "1", args, approval)

      assert {:error, %{code: :unavailable}} = change("mkdir", "dir/new")

      for target <- [path, "alias", "../secret", sentinel] do
        assert {:error, %{code: :unavailable}} = read("read", target)
        assert {:error, %{code: :unavailable}} = read("metadata", target)
        assert {:error, %{code: :unavailable}} = write(target, "changed")
        assert {:error, %{code: :unavailable}} = change("chmod", target, %{"mode" => "0400"})
      end

      assert File.read!(sentinel) == "protected"
      assert File.stat!(sentinel).mode == mode
      refute File.exists?(Path.join(ctx.tmp_dir, "new"))
    end
  else
    test "unavailable hosts fail closed for workspace reads" do
      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@reader, "workspace.list", "1", input("."))
    end
  end
end
