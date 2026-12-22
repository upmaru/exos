defmodule ExOS.WorkspaceTest do
  use ExOS.DataCase, async: false

  alias ExOS.Capability.{Approvals, Registry, Schema}
  alias ExOS.{Catalog, Dispatcher, Workspace}
  alias ExOS.Workspace.Resolver

  @moduletag :tmp_dir
  @reads ~w(workspace.download workspace.list workspace.metadata workspace.read workspace.search)
  @writes ~w(workspace.write workspace.mkdir workspace.chmod workspace.copy workspace.move workspace.delete workspace.upload)
  @caller %{gateway: "local", principal: "worker", target: "pi", scopes: @reads ++ @writes}
  @reader %{@caller | scopes: @reads}
  @owner %{@caller | principal: "owner", scopes: ["approvals.decide"]}

  setup %{tmp_dir: tmp} do
    provision_reader()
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

  test "search requires a separate grant and returns only bounded integer arrays" do
    assert {:ok, %{results: [search]}} = Catalog.search(@reader, %{"query" => "workspace.search"})
    schema = search.result_schema
    assert Schema.valid?(schema, :result)
    refute Schema.valid?(schema)
    refute Schema.valid?(put_in(schema, ["properties", "offsets", "items", "min"], 0), :result)
    refute Schema.valid?(put_in(schema, ["properties", "offsets", "maxItems"], 33), :result)
    valid = %{"path" => "notes", "offsets" => [0, 42], "truncated" => false}
    assert Schema.accepts?(schema, valid)

    for invalid <- [[nil], ["1"], [true], [1.5], List.duplicate(0, 33)] do
      refute Schema.accepts?(schema, %{valid | "offsets" => invalid})
    end

    reader = %{@reader | scopes: ["workspace.read"]}

    assert {:error, %{code: :unavailable}} =
             Dispatcher.dispatch(
               reader,
               "workspace.search",
               "1",
               input("notes", %{"query" => "x"})
             )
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
            {"workspace.mkdir", input("other")},
            {"workspace.copy", input("notes", %{"destination" => "other"})},
            {"workspace.move", input("notes", %{"destination" => "other"})},
            {"workspace.delete", input("notes")},
            {"workspace.upload", manifest("notes", "x")}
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

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp manifest(path, data) do
    input(path, %{"bytes" => byte_size(data), "sha256" => sha256(data)})
  end

  test "only the approved manifest can consume the stream and approval" do
    op = "workspace.upload"
    args = manifest("file", "abc")
    owner = self()

    chunks =
      Stream.map(["abc"], fn bytes ->
        send(owner, :consumed)
        bytes
      end)

    assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, op, "1", args)
    assert plan.input == args
    assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)
    id = plan.approval_id

    for other <- [
          %{args | "bytes" => 4},
          %{args | "path" => "different"},
          manifest("file", "xyz")
        ] do
      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch_stream(@caller, op, "1", other, id, chunks)
    end

    assert {:error, %{code: :invalid_input}} = Dispatcher.dispatch(@caller, op, "1", args, id)
    refute_received :consumed

    if :os.type() == {:unix, :linux} do
      assert {:ok, %{result: %{"complete" => true}}} =
               Dispatcher.dispatch_stream(@caller, op, "1", args, id, chunks)

      assert_received :consumed
    else
      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch_stream(@caller, op, "1", args, id, chunks)
    end

    assert {:error, %{code: :approval_required}} =
             Dispatcher.dispatch_stream(@caller, op, "1", args, id, chunks)

    refute_received :consumed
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

    defp upload(args, chunks) do
      id = approve("workspace.upload", args)
      Dispatcher.dispatch_stream(@caller, "workspace.upload", "1", args, id, chunks)
    end

    defp download(path, offset, limit) do
      args = input(path, %{"offset" => offset, "limit" => limit})
      Dispatcher.dispatch(@reader, "workspace.download", "1", args)
    end

    test "approved binary stream round trips by digest across exact chunk boundaries", ctx do
      path = Path.join(ctx.root, "large")
      File.write!(path, "earlier complete version")
      data = :crypto.strong_rand_bytes(24 * 3072)
      args = manifest("large", data)
      digest = args["sha256"]
      size = byte_size(data)

      chunks = for <<chunk::binary-size(3072) <- data>>, do: chunk

      assert {:ok, %{result: %{"complete" => true, "sha256" => ^digest, "bytes" => ^size}}} =
               upload(args, chunks)

      assert {:error, %{code: :limit_exceeded}} = read("read", "large")

      downloaded =
        for index <- 0..23, into: <<>> do
          assert {:ok, %{result: result}} = download("large", index * 3072, 3072)
          assert result["next_offset"] == (index + 1) * 3072
          assert result["eof"] == (index == 23)
          assert result["truncated"] == (index != 23)
          Base.decode64!(result["content_base64"])
        end

      assert sha256(downloaded) == digest
      assert File.read!(path) == data

      assert {:ok, %{result: %{"eof" => true, "content_base64" => ""}}} =
               download("large", size, 42)

      assert {:ok, %{result: %{"complete" => true, "bytes" => 0}}} =
               upload(manifest("empty", ""), [])

      assert File.read!(Path.join(ctx.root, "empty")) == ""
    end

    test "limits and incomplete inputs preserve the prior file without a visible staging name",
         ctx do
      path = Path.join(ctx.root, "file")
      File.write!(path, "old")
      args = manifest("file", "abcdef")
      owner = self()

      interrupted =
        Stream.map(["abc", "def"], fn
          "abc" ->
            "abc"

          "def" ->
            send(owner, {:staged, File.ls!(ctx.root), File.read!(path)})
            raise "adapter disconnected"
        end)

      assert {:error, %{code: :incomplete}} = upload(args, interrupted)
      assert_received {:staged, ["file"], "old"}

      for chunks <- [["abc"], ["abc", "deg"], ["abcdef", "x"], []] do
        assert {:error, %{code: :incomplete}} = upload(args, chunks)
      end

      for chunks <- [[""], [:invalid], [:binary.copy("x", 3073)]] do
        assert {:error, %{code: :transfer_limit}} = upload(args, chunks)
      end

      assert {:error, %{code: :transfer_limit}} = upload(%{args | "bytes" => 8_388_609}, [])

      for {offset, limit} <- [{-1, 1}, {0, 0}, {0, 3073}, {9_007_199_254_740_991, 1}] do
        assert {:error, %{code: :limit_exceeded}} = download("file", offset, limit)
      end

      assert File.read!(path) == "old"
      assert File.ls!(ctx.root) == ["file"]
    end

    test "chunk-count exhaustion stops pulling immediately and leaves no file", ctx do
      parent = self()
      data = :binary.copy("x", 4097)

      chunks =
        Stream.map(1..4098, fn index ->
          if index == 4098, do: send(parent, :overread)
          "x"
        end)

      assert {:error, %{code: :transfer_limit}} = upload(manifest("large", data), chunks)
      refute_received :overread
      assert File.ls!(ctx.root) == []
    end

    test "exact upload size is insufficient without clean end of input", ctx do
      path = Path.join(ctx.root, "old")
      File.write!(path, "previous")

      chunks =
        Stream.map(["complete", :disconnect], fn
          :disconnect -> exit(:closed)
          bytes -> bytes
        end)

      assert {:error, %{code: :incomplete}} = upload(manifest("old", "complete"), chunks)
      assert File.read!(path) == "previous"
    end

    test "a caller disconnect after staging cannot commit even a matching suffix", ctx do
      path = Path.join(ctx.root, "file")
      File.write!(path, "old")
      owner = self()

      chunks =
        Stream.map(["abc", "def"], fn
          "abc" ->
            "abc"

          "def" ->
            send(owner, {:waiting, self()})

            receive do
              :resume -> "def"
            end
        end)

      args = manifest("file", "abcdef")
      approval = approve("workspace.upload", args)

      {caller, monitor} =
        spawn_monitor(fn ->
          Dispatcher.dispatch_stream(@caller, "workspace.upload", "1", args, approval, chunks)
        end)

      assert_receive {:waiting, worker}, 2000
      worker_ref = Process.monitor(worker)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      send(worker, :resume)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 2000
      assert File.read!(path) == "old"
      assert File.ls!(ctx.root) == ["file"]
    end

    test "withdrawal during the stream prevents publication", ctx do
      chunks =
        Stream.map(["abc", "def"], fn
          "abc" ->
            "abc"

          "def" ->
            Application.put_env(:exos, Dispatcher, %{})
            "def"
        end)

      assert {:error, %{code: :incomplete}} = upload(manifest("new", "abcdef"), chunks)
      assert File.ls!(ctx.root) == []
    end

    test "refuses a destination switched while streaming and a new leaf that appeared", ctx do
      file = Path.join(ctx.root, "file")
      sentinel = Path.join(ctx.tmp_dir, "outside")
      File.write!(sentinel, "protected")
      File.write!(file, "prior")

      switched =
        Stream.map(["a", "b"], fn
          "a" ->
            "a"

          "b" ->
            File.rename!(file, file <> ".old")
            File.ln_s!(sentinel, file)
            "b"
        end)

      assert {:error, %{code: :incomplete}} = upload(manifest("file", "ab"), switched)
      assert File.read!(sentinel) == "protected"
      assert File.read!(file <> ".old") == "prior"
      assert {:error, %{code: :unavailable}} = download("file", 0, 32)
      assert {:error, %{code: :unavailable}} = upload(manifest("file", "ab"), ["ab"])
      assert {:error, %{code: :unavailable}} = upload(manifest("../outside", "ab"), ["ab"])

      new = Path.join(ctx.root, "new")

      source =
        Stream.map(["ab"], fn chunk ->
          File.write!(new, "winner")
          chunk
        end)

      assert {:error, %{code: :unavailable}} = upload(manifest("new", "ab"), source)
      assert File.read!(new) == "winner"
    end

    defp change(action, path, extra \\ %{}) do
      id = "workspace." <> action
      args = input(path, extra)
      Dispatcher.dispatch(@caller, id, "1", args, approve(id, args))
    end

    defp write(path, bytes),
      do: change("write", path, %{"content_base64" => Base.encode64(bytes)})

    defp search(path, query) do
      Dispatcher.dispatch(@reader, "workspace.search", "1", input(path, %{"query" => query}))
    end

    test "copy, move, search and approved deletion preserve the original", ctx do
      bytes = <<0, 255>> <> "hello λ hello"
      encoded = Base.encode64(bytes)
      assert {:ok, _} = change("mkdir", "src")
      assert {:ok, _} = write("src/original", bytes)

      assert {:ok, %{result: %{"path" => "src/original", "destination" => "copy"}}} =
               change("copy", "src/original", %{"destination" => "copy"})

      copy = Path.join(ctx.root, "copy")
      assert File.read!(copy) == bytes
      inode = File.stat!(copy).inode

      assert {:ok, %{result: %{"path" => "copy", "destination" => "src/moved"}}} =
               change("move", "copy", %{"destination" => "src/moved"})

      refute File.exists?(copy)
      assert File.stat!(Path.join(ctx.root, "src/moved")).inode == inode

      assert {:ok,
              %{result: %{"path" => "src/moved", "offsets" => [2, 11], "truncated" => false}}} =
               search("src/moved", "hello")

      id = "workspace.delete"
      args = input("src/moved")
      assert {:error, %{code: :approval_required}} = Dispatcher.dispatch(@caller, id, "1", args)
      assert {:ok, %{result: plan}} = Dispatcher.dry_run(@caller, id, "1", args)
      assert plan.input == args
      assert plan.operation_id == id
      assert plan.effects == "destructive"
      assert {:ok, %{result: %{"content_base64" => ^encoded}}} = read("read", "src/moved")
      assert {:ok, :approve} = Approvals.decide(@owner, plan, :approve)

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, id, "1", input("src/original"), plan.approval_id)

      assert {:ok, %{result: %{"deleted" => true, "path" => "src/moved"}}} =
               Dispatcher.dispatch(@caller, id, "1", args, plan.approval_id)

      assert {:error, %{code: :not_found}} = read("read", "src/moved")
      assert {:ok, %{result: %{"content_base64" => ^encoded}}} = read("read", "src/original")
      assert {:ok, _} = write("src/moved", "new occupant")

      assert {:error, %{code: :approval_required}} =
               Dispatcher.dispatch(@caller, id, "1", args, plan.approval_id)

      assert File.read!(Path.join(ctx.root, "src/moved")) == "new occupant"
    end

    test "search bounds matches and bytes independently and never returns snippets", ctx do
      file = Path.join(ctx.root, "notes")
      File.write!(file, String.duplicate("aa", 32))
      assert {:ok, %{result: %{"offsets" => exact, "truncated" => false}}} = search("notes", "aa")
      assert exact == Enum.to_list(0..62//2)
      File.write!(file, "aa", [:append])
      assert {:ok, %{result: %{"offsets" => ^exact, "truncated" => true}}} = search("notes", "aa")

      File.write!(file, String.duplicate("a", 3071) <> ".")
      assert {:ok, %{result: %{"offsets" => [3071], "truncated" => false}}} = search("notes", ".")
      File.write!(file, "private", [:append])
      assert {:ok, %{result: result}} = search("notes", ".private")
      assert result == %{"offsets" => [], "truncated" => true, "path" => "notes"}
      assert {:error, %{code: :unavailable}} = search("notes", "")
      assert {:error, %{code: :unavailable}} = search("notes", String.duplicate("λ", 128))
      assert {:error, %{code: :invalid_input}} = search("notes", String.duplicate("a", 256))
      assert {:error, %{code: :unavailable}} = search(".", "private")

      assert {:error, %{code: :unavailable}} =
               change("copy", "notes", %{"destination" => "partial"})

      refute File.exists?(Path.join(ctx.root, "partial"))
    end

    test "both move endpoints are bound to the approval and cannot replace files", ctx do
      for name <- ["a", "b"], do: File.write!(Path.join(ctx.root, name), name)
      id = "workspace.move"
      args = input("a", %{"destination" => "new"})
      approval = approve(id, args)

      for changed <- [
            %{args | "path" => "b"},
            %{args | "destination" => "different"},
            %{args | "workspace" => "other"}
          ] do
        assert {:error, %{code: :approval_required}} =
                 Dispatcher.dispatch(@caller, id, "1", changed, approval)
      end

      for action <- ["copy", "move"], dest <- ["a", "b", "./new", "new" <> <<0>> <> "bad"] do
        assert {:error, %{code: :unavailable}} = change(action, "a", %{"destination" => dest})
      end

      for name <- ["a", "b"], do: assert(File.read!(Path.join(ctx.root, name)) == name)
      refute File.exists?(Path.join(ctx.root, "different"))
      assert {:ok, _} = Dispatcher.dispatch(@caller, id, "1", args, approval)
      assert File.read!(Path.join(ctx.root, "new")) == "a"
    end

    test "source and destination redirection after preview leave outside files untouched", ctx do
      sentinel = Path.join(ctx.tmp_dir, "token")
      File.write!(sentinel, "protected")
      File.write!(Path.join(ctx.root, "token"), "inside")
      dir = Path.join(ctx.root, "dir")
      File.mkdir!(dir)
      File.write!(Path.join(dir, "token"), "before")
      source = input("dir/token", %{"destination" => "moved"})
      destination = input("token", %{"destination" => "dir/new"})
      id = "workspace.move"
      from = approve(id, source)
      to = approve(id, destination)
      File.rename!(dir, dir <> "-saved")
      File.ln_s!(ctx.tmp_dir, dir)
      File.ln_s!(sentinel, Path.join(ctx.root, "link"))
      assert {:error, %{code: :unavailable}} = Dispatcher.dispatch(@caller, id, "1", source, from)

      assert {:error, %{code: :unavailable}} =
               Dispatcher.dispatch(@caller, id, "1", destination, to)

      for path <- ["../token", sentinel, "dir/token", "link", "dir-saved"] do
        assert {:error, %{code: :unavailable}} = search(path, "protected")
        assert {:error, %{code: :unavailable}} = change("delete", path)

        for action <- ["copy", "move"] do
          assert {:error, %{code: :unavailable}} =
                   change(action, path, %{"destination" => "moved"})

          assert {:error, %{code: :unavailable}} =
                   change(action, "token", %{"destination" => path})
        end
      end

      assert {:error, %{code: :unavailable}} =
               change("copy", "token", %{"destination" => "dir/new"})

      assert File.read!(sentinel) == "protected"
      assert File.read!(Path.join(ctx.root, "token")) == "inside"
      assert File.read!(Path.join(ctx.root, "dir-saved/token")) == "before"
      refute File.exists?(Path.join(ctx.tmp_dir, "new"))
      refute File.exists?(Path.join(ctx.root, "moved"))
    end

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
