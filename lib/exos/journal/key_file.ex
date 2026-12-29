defmodule ExOS.Journal.KeyFile do
  @moduledoc """
  Makes, checks and publishes the key that signs journal checkpoints.

  A deployment runs `main/0` with `bin/exos eval` before ExOS starts. It makes a key only if
  no file has the name, and it never replaces or changes one that has. Afterwards the raw
  public key is in a file that every local user can read. The exit status is 0 if the key is
  ready, 65 if its file is damaged and 1 for any other failure.

  The key is written under a random name in the same directory, read back and tested. Only
  then does it get its name, as a hard link, which fails if the name exists. A run that is
  stopped leaves the complete key or none, and the next run removes the random name.

  Messages name the failed operation and an error code. Exceptions are never printed, because
  they can hold the arguments of a call.
  """

  import Bitwise, only: [band: 2]

  alias Teals.MLDSA65

  @failed 1
  @damaged 65

  # PKCS#8 with the 32-byte seed, the only form that Teals loads.
  @size 54
  @test_message "exos-checkpoint-key-test/1" <> <<0>>

  @doc "Runs with the two paths in the environment and stops the VM with the exit status."
  @spec main() :: no_return()
  def main do
    key = System.fetch_env!("EXOS_CHECKPOINT_KEY_FILE")
    public = System.fetch_env!("EXOS_CHECKPOINT_PUBLIC_KEY_FILE")
    System.halt(run(key, public))
  end

  @doc """
  Returns the exit status. `done` is called after each operation with its name, so that a
  test can stop the run there.
  """
  @spec run(Path.t(), Path.t(), (String.t() -> term())) :: 0 | 1 | 65
  def run(key, public, done \\ fn _ -> :ok end) do
    draft = draft(public)

    try do
      step(done, "compare the directories", fn -> separate(key, public) end)
      # First of all, so that no earlier one outlives a failure.
      step(done, "remove the earlier public key", fn -> remove(public) end)

      # The BEAM cannot ask for its user ID, but a new file has it.
      file = step(done, "create the public key file", fn -> create(draft) end)
      %{uid: uid} = step(done, "look at the public key file", fn -> File.lstat(draft) end)

      step(done, "check the directory of the key", fn -> private(Path.dirname(key), uid) end)
      clean(done, key)

      handle =
        if exists?(done, key), do: load(done, key, uid, @damaged), else: make(done, key, uid)

      bytes = step(done, "derive the public key", fn -> MLDSA65.public_key(handle) end)

      step(done, "write the public key", fn -> :file.write(file, bytes) end)
      step(done, "close the public key file", fn -> :file.close(file) end)
      step(done, "open the public key for everybody", fn -> File.chmod(draft, 0o444) end)
      step(done, "name the public key", fn -> File.rename(draft, public) end)
      0
    catch
      :throw, {__MODULE__, status, message} ->
        say(message)
        status

      _, _ ->
        say("Failed.")
        @failed
    after
      File.rm(draft)
    end
  end

  defp make(done, key, uid) do
    draft = draft(key)

    try do
      der = step(done, "make a key", &generate/0)
      file = step(done, "create the new key file", fn -> create(draft) end)
      # Before it has any content.
      step(done, "protect the new key file", fn -> File.chmod(draft, 0o400) end)
      step(done, "write the new key", fn -> :file.write(file, der) end)
      step(done, "flush the new key", fn -> :file.sync(file) end)
      step(done, "close the new key file", fn -> :file.close(file) end)

      handle = load(done, draft, uid, @failed)
      step(done, "test the new key", fn -> try_signature(handle) end)

      case step(done, "name the new key", fn -> link(draft, key) end) do
        :linked ->
          # At once, so that no later failure can hide it.
          say("Made a new key.")
          done.("report the new key")
          step(done, "flush the directory of the key", fn -> flush(Path.dirname(key)) end)
          handle

        # Another run was faster.
        :exists ->
          load(done, key, uid, @damaged)
      end
    after
      File.rm(draft)
    end
  end

  # Only a returned error can mean a damaged file. An exception cannot.
  defp load(done, path, uid, status) do
    what = if status == @damaged, do: "load the key", else: "load the new key"

    step(done, what, status, fn ->
      with {:ok, stat} <- File.lstat(path),
           :ok <- shape(stat, uid),
           {:ok, der} <- :file.read_file(path, [:raw]),
           do: MLDSA65.load_key(der)
    end)
  end

  defp shape(%{type: type}, _) when type != :regular, do: {:error, :not_a_regular_file}
  defp shape(%{size: size}, _) when size != @size, do: {:error, :wrong_size}
  defp shape(%{mode: mode}, _) when band(mode, 0o7777) != 0o400, do: {:error, :wrong_mode}
  defp shape(%{uid: uid}, uid), do: :ok
  defp shape(_, _), do: {:error, :wrong_owner}

  defp exists?(done, key) do
    step(done, "look for the key", @damaged, fn ->
      case File.lstat(key) do
        {:ok, _} -> {:ok, true}
        {:error, :enoent} -> {:ok, false}
        error -> error
      end
    end)
  end

  defp generate, do: with({:ok, _, der} <- MLDSA65.generate_key(), do: {:ok, der})

  defp try_signature(handle) do
    with {:ok, public} <- MLDSA65.public_key(handle),
         {:ok, signature} <- MLDSA65.sign(handle, @test_message),
         do: MLDSA65.verify(public, @test_message, signature)
  end

  defp link(draft, key) do
    case File.ln(draft, key) do
      :ok -> {:ok, :linked}
      {:error, :eexist} -> {:ok, :exists}
      error -> error
    end
  end

  # Removes what an earlier run left. One that was stopped between naming its key and the end
  # may not have reported it.
  defp clean(done, key) do
    directory = Path.dirname(key)
    draft = ~r/\A\.#{Regex.escape(Path.basename(key))}\.[0-9a-f]{32}\.new\z/
    names = step(done, "list the directory of the key", fn -> File.ls(directory) end)

    for name <- names, name =~ draft, do: discard(done, Path.join(directory, name), key)
  end

  defp discard(done, path, key) do
    if step(done, "compare an unfinished key", fn -> same_file(path, key) end),
      do: say("An earlier start made a new key.")

    step(done, "remove an unfinished key", fn -> remove(path) end)
  end

  defp same_file(path, other) do
    case {File.lstat(path), File.lstat(other)} do
      {{:ok, %{inode: inode}}, {:ok, %{inode: inode}}} -> {:ok, true}
      _ -> {:ok, false}
    end
  end

  # The public file is removed first, and its directory is open to everybody.
  defp separate(key, public) do
    case {File.stat(Path.dirname(key)), File.stat(Path.dirname(public))} do
      {{:ok, %{inode: inode, major_device: device}}, {:ok, %{inode: inode, major_device: device}}} ->
        {:error, :same_directory}

      _ ->
        :ok
    end
  end

  defp private(directory, uid) do
    case File.lstat(directory) do
      {:ok, %{type: :directory, uid: ^uid, mode: mode}} when band(mode, 0o077) == 0 -> :ok
      {:ok, %{type: :directory}} -> {:error, :not_private}
      {:ok, _} -> {:error, :not_a_directory}
      error -> error
    end
  end

  # Raw files stay in this process, so no other one ever has the key in a message.
  defp create(path), do: :file.open(path, [:raw, :binary, :write, :exclusive])

  defp remove(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp flush(directory) do
    with {:ok, file} <- :file.open(directory, [:raw, :read, :directory]) do
      try do
        :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  defp draft(path) do
    random = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{random}.new")
  end

  defp step(done, what, status \\ @failed, fun) do
    result =
      try do
        result = fun.()
        if result == :ok or match?({:ok, _}, result), do: done.(what)
        result
      catch
        _, _ -> fail(@failed, what)
      end

    case result do
      :ok -> :ok
      {:ok, value} -> value
      {:error, :unavailable} -> fail(@failed, what, :teals_unavailable)
      {:error, reason} when is_atom(reason) -> fail(status, what, reason)
      _ -> fail(status, what)
    end
  end

  defp fail(status, what, reason \\ :unexpected) do
    damaged = if status == @damaged, do: " The file is damaged and stays as it is."
    throw({__MODULE__, status, "Could not #{what}: #{reason}.#{damaged}"})
  end

  defp say(message), do: IO.puts(:stderr, "ExOS checkpoint key: #{message}")
end
