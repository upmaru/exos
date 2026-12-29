defmodule ExOS.IncusAccess.FilesTest do
  use ExUnit.Case, async: true

  alias ExOS.IncusAccess.{Disk, Files, Lists, Record, State}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {directory, owner} = Disk.state(tmp)
    {:ok, directory: directory, owner: owner}
  end

  test "a directory of another owner is not private", %{directory: directory, owner: owner} do
    assert Files.private(directory, owner) == :ok
    assert Files.private(directory, owner + 1) == {:error, :unusable}
  end

  test "a file is made only if there is none", %{directory: directory} do
    path = Path.join(directory, "file")
    done = fn _ -> :ok end
    assert Files.create(path, 0o600, "first", done) == :ok
    assert Files.create(path, 0o600, "second", done) == {:error, :eexist}
    assert File.read!(path) == "first"
  end

  test "a file is closed after an error too", %{directory: directory} do
    path = Path.join(directory, "file")

    # Without its name the file cannot get its mode.
    done = fn "create file" -> File.rm!(path) end
    create = fn -> Files.create(path, 0o600, "content", done) end
    assert traced(create, close: 1) == {{:error, :enoent}, [:close]}
    assert traced(fn -> Files.flush(directory) end, close: 1) == {:ok, [:close]}
  end

  # The names of the operations say nothing about the disk, so this looks at the calls.
  test "everything is flushed before the record names it", context do
    {:ok, record, :none} = State.open(context.directory, context.owner, Lists.now())
    list = Lists.accepted()

    # The numbers of the list: the file, its name, the directory.
    assert {{:ok, seen}, calls} = traced(fn -> Record.see(record, list) end)
    assert calls == [:sync, :rename, :sync]

    # Key, certificate, their directory and the one above it, and then the record.
    assert {{:ok, _}, calls} = traced(fn -> State.prepare(seen, list, Lists.now()) end)
    assert calls == [:sync, :sync, :sync, :sync, :sync, :rename, :sync]
  end

  defp traced(fun, functions \\ [sync: 1, rename: 2]) do
    session = :trace.session_create(:files, self(), [])
    task = Task.async(fn -> receive do: (:go -> fun.()) end)
    :trace.process(session, task.pid, true, [:call])

    for {name, arity} <- functions,
        do: :trace.function(session, {:file, name, arity}, true, [])

    send(task.pid, :go)
    result = Task.await(task)
    delivered = :trace.delivered(session, task.pid)
    receive do: ({:trace_delivered, _, ^delivered} -> :ok)
    :trace.session_destroy(session)
    {result, calls()}
  end

  defp calls do
    receive do
      {:trace, _, :call, {:file, name, _}} -> [name | calls()]
    after
      0 -> []
    end
  end
end
