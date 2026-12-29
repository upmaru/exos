defmodule ExOS.Journal.KeyFileTest do
  # It captures standard error, which all tests share.
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureIO

  alias ExOS.Journal.KeyFile
  alias Teals.MLDSA65

  @moduletag :tmp_dir
  @made "ExOS checkpoint key: Made a new key.\n"

  setup %{tmp_dir: tmp} do
    for name <- ~w(secret open), do: File.mkdir!(Path.join(tmp, name))
    File.chmod!(Path.join(tmp, "secret"), 0o700)
    {:ok, key: Path.join(tmp, "secret/checkpoint.der"), public: Path.join(tmp, "open/public.key")}
  end

  # Every run here also has to keep the private key out of its output and out of every file
  # beside the directory of the key.
  defp run(context, done \\ fn _ -> :ok end) do
    checked(context, fn -> KeyFile.run(context.key, context.public, done) end)
  end

  defp checked(context, fun) do
    before = secrets(context)

    {status, output} = with_io(:stderr, fun)

    for secret <- Enum.uniq(before ++ secrets(context)) do
      refute output =~ secret

      for path <- Path.wildcard(Path.join(context.tmp_dir, "open/**"), match_dot: true),
          do: refute(File.read!(path) =~ secret)
    end

    {status, output}
  end

  defp secrets(context) do
    for path <- Path.wildcard(Path.join(context.tmp_dir, "secret/**"), match_dot: true),
        File.regular?(path),
        {:ok, der} when byte_size(der) >= 32 <- [File.read(path)],
        bytes <- [der, binary_part(der, byte_size(der), -32)],
        form <- forms(bytes),
        do: form
  end

  defp forms(bytes) do
    [
      bytes,
      Base.encode64(bytes, padding: false),
      Base.url_encode64(bytes, padding: false),
      Base.encode16(bytes),
      Base.encode16(bytes, case: :lower),
      bytes |> :binary.bin_to_list() |> Enum.join(", "),
      bytes |> :binary.bin_to_list() |> Enum.join(",")
    ]
  end

  # What a file is, without following a link.
  defp file(path) do
    stat = File.lstat!(path)
    content = if stat.type == :regular and band(stat.mode, 0o400) != 0, do: File.read(path)
    {Map.drop(stat, [:atime, :__struct__]), content}
  end

  defp names(directory), do: directory |> File.ls!() |> Enum.sort()

  defp valid!(%{key: key, public: public, tmp_dir: tmp}) do
    assert %{type: :regular, size: 54, mode: mode} = File.lstat!(key)
    assert band(mode, 0o7777) == 0o400
    assert {:ok, handle} = MLDSA65.load_key(File.read!(key))
    assert {:ok, bytes} = MLDSA65.public_key(handle)
    assert byte_size(bytes) == 1952
    assert File.read!(public) == bytes
    assert band(File.lstat!(public).mode, 0o7777) == 0o444
    assert names(Path.join(tmp, "secret")) == ["checkpoint.der"]
    {:ok, signature} = MLDSA65.sign(handle, "message")
    assert :ok = MLDSA65.verify(bytes, "message", signature)
    bytes
  end

  defp steps(context) do
    test = self()
    {0, _} = run(context, &send(test, {:step, &1}))
    received([])
  end

  defp received(steps) do
    receive do
      {:step, step} -> received([step | steps])
    after
      0 -> Enum.reverse(steps)
    end
  end

  defp again(context) do
    for path <- [context.key, context.public], do: File.rm!(path)
    context
  end

  test "a first start makes a key and says so, and a later one leaves it", context do
    assert run(context) == {0, @made}
    public = valid!(context)
    before = file(context.key)

    assert run(context) == {0, ""}
    assert valid!(context) == public
    assert file(context.key) == before
  end

  test "the public key belongs to the key that is there", context do
    {:ok, handle, der} = MLDSA65.generate_key()
    File.write!(context.key, der)
    File.chmod!(context.key, 0o400)
    File.write!(context.public, "of an earlier key")

    assert run(context) == {0, ""}
    assert {:ok, valid!(context)} == MLDSA65.public_key(handle)
  end

  test "a damaged key stays as it is and leaves no public key", context do
    {:ok, _, der} = MLDSA65.generate_key()
    elsewhere = Path.join(context.tmp_dir, "secret/elsewhere")
    File.write!(elsewhere, der)
    File.chmod!(elsewhere, 0o400)

    write = fn bytes, mode ->
      fn path ->
        File.write!(path, bytes)
        File.chmod!(path, mode)
      end
    end

    damaged = [
      {"wrong_size", write.("", 0o400)},
      {"wrong_size", write.(binary_part(der, 0, 53), 0o400)},
      {"wrong_size", write.(der <> "\n", 0o400)},
      {"invalid_private_key", write.(:binary.copy(<<0>>, 54), 0o400)},
      {"wrong_mode", write.(der, 0o600)},
      {"wrong_mode", write.(der, 0o440)},
      {"wrong_mode", write.(der, 0o000)},
      {"not_a_regular_file", &File.ln_s!(elsewhere, &1)},
      {"not_a_regular_file", &File.ln_s!("nowhere", &1)},
      {"not_a_regular_file", &File.mkdir!/1}
    ]

    for {reason, damage} <- damaged do
      damage.(context.key)
      File.write!(context.public, "of an earlier start")
      before = file(context.key)

      assert {65, output} = run(context)

      assert output ==
               "ExOS checkpoint key: Could not load the key: #{reason}. " <>
                 "The file is damaged and stays as it is.\n"

      assert file(context.key) == before
      assert names(Path.join(context.tmp_dir, "secret")) == ["checkpoint.der", "elsewhere"]
      assert names(Path.join(context.tmp_dir, "open")) == []
      File.rm_rf!(context.key)
    end
  end

  test "any error but a missing file counts as damaged", context do
    context = %{context | key: Path.join(Path.dirname(context.key), String.duplicate("k", 300))}
    assert {65, output} = run(context)
    assert output =~ "Could not look for the key: enametoolong. The file is damaged"
    assert names(Path.join(context.tmp_dir, "secret")) == []
  end

  test "a directory that is missing or open to others is refused", context do
    directory = Path.dirname(context.key)

    cases = [
      {"enoent", fn -> File.rmdir!(directory) end},
      {"not_a_directory", fn -> File.write!(directory, "") end},
      {"not_a_directory",
       fn ->
         File.rm!(directory)
         target = Path.join(context.tmp_dir, "target")
         File.mkdir!(target)
         File.chmod!(target, 0o700)
         File.ln_s!(target, directory)
       end},
      {"not_private",
       fn ->
         File.rm!(directory)
         File.mkdir!(directory)
         File.chmod!(directory, 0o710)
       end},
      {"not_private", fn -> File.chmod!(directory, 0o704) end}
    ]

    for {reason, change} <- cases do
      change.()
      File.write!(context.public, "of an earlier start")
      before = File.lstat(directory)

      assert run(context) ==
               {1, "ExOS checkpoint key: Could not check the directory of the key: #{reason}.\n"}

      assert File.lstat(directory) == before
      if match?({:ok, %{type: :directory}}, before), do: assert(names(directory) == [])
      assert names(Path.join(context.tmp_dir, "open")) == []
    end
  end

  test "the key and the public key need two directories", context do
    assert {0, _} = run(context)
    before = file(context.key)
    link = Path.join(context.tmp_dir, "link")
    File.ln_s!(Path.dirname(context.key), link)

    for public <- [
          context.key,
          Path.join(link, "checkpoint.der"),
          Path.join(Path.dirname(context.key), "public.key")
        ] do
      assert {1, output} = run(%{context | public: public})
      assert output =~ "compare the directories: same_directory."
      assert file(context.key) == before
      assert names(Path.dirname(context.key)) == ["checkpoint.der"]
    end
  end

  test "a stop after any operation leaves the whole key or none", context do
    steps = steps(context)
    assert "name the new key" in steps

    for {step, index} <- Enum.with_index(steps) do
      again(context)
      test = self()

      {left, first} =
        checked(context, fn ->
          {pid, ref} =
            spawn_monitor(fn ->
              count = :counters.new(1, [])

              KeyFile.run(context.key, context.public, fn _ ->
                if :counters.get(count, 1) == index do
                  send(test, :stop)
                  Process.sleep(:infinity)
                end

                :counters.add(count, 1, 1)
              end)
            end)

          assert_receive :stop, 5_000
          Process.exit(pid, :kill)
          assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000
          File.read(context.key)
        end)

      named? = index >= Enum.find_index(steps, &(&1 == "name the new key"))
      assert match?({:ok, _}, left) == named?, step

      assert {0, second} = run(context)
      valid!(context)

      if named? do
        assert left == File.read(context.key)
        # It is never made without a line, also if the stop was before the line.
        assert first <> second =~ ~r/(Made a|An earlier start made a) new key\./
      else
        assert {first, second} == {"", @made}
      end

      assert run(context) == {0, ""}
    end
  end

  test "a failure after any operation says only what failed", context do
    steps = steps(context)

    for {step, index} <- Enum.with_index(steps), step != "report the new key" do
      again(context)
      File.write!(context.public, "of an earlier start")
      count = :counters.new(1, [])

      {status, output} =
        run(context, fn _ ->
          :counters.add(count, 1, 1)
          # An error that has the key, like that of a call with it as an argument.
          if :counters.get(count, 1) == index + 1, do: :erlang.error({:badarg, secrets(context)})
        end)

      assert status == 1
      if step == "flush the directory of the key", do: assert(output =~ @made)

      assert output |> String.replace(@made, "") ==
               "ExOS checkpoint key: Could not #{step}: unexpected.\n"

      if index > 0 and step != "name the public key",
        do: assert(names(Path.dirname(context.public)) == [])

      assert names(Path.dirname(context.key)) in [[], ["checkpoint.der"]]
      assert {0, _} = run(context)
      valid!(context)
    end
  end

  describe "two runs at once" do
    # Runs until `step`, and then waits for `:go`.
    defp until(context, step) do
      test = self()

      task =
        Task.async(fn ->
          KeyFile.run(context.key, context.public, fn
            ^step ->
              send(test, {:waits, self()})
              receive do: (:go -> :ok)

            _ ->
              :ok
          end)
        end)

      assert_receive {:waits, pid} when pid == task.pid, 5_000
      task
    end

    defp go(task) do
      send(task.pid, :go)
      Task.await(task)
    end

    test "both find no key, and only one gives its key the name", context do
      {_, output} =
        checked(context, fn ->
          first = until(context, "look for the key")
          second = until(context, "look for the key")
          assert go(second) == 0
          key = File.read!(context.key)
          assert go(first) == 0
          assert File.read!(context.key) == key
        end)

      assert output == @made
      valid!(context)
    end

    test "one removes the unfinished key of the other, which then fails", context do
      {_, output} =
        checked(context, fn ->
          first = until(context, "test the new key")
          assert KeyFile.run(context.key, context.public) == 0
          key = File.read!(context.key)
          assert go(first) == 1
          assert File.read!(context.key) == key
        end)

      assert output == @made <> "ExOS checkpoint key: Could not name the new key: enoent.\n"
      valid!(context)
    end
  end

  describe "the program" do
    # As `bin/exos eval` runs it: a VM of its own without the application.
    defp program(context, teals \\ Application.app_dir(:teals)) do
      paths = for app <- [Application.app_dir(:exos), teals], do: Path.join(app, "ebin")

      env = [
        {"EXOS_CHECKPOINT_KEY_FILE", context.key},
        {"EXOS_CHECKPOINT_PUBLIC_KEY_FILE", context.public}
      ]

      args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", "ExOS.Journal.KeyFile.main()"]

      checked(context, fn ->
        {output, status} = System.cmd("elixir", args, env: env, stderr_to_stdout: true)
        IO.write(:stderr, output)
        status
      end)
    end

    test "ends with the exit status", context do
      assert program(context) == {0, @made}
      public = valid!(context)
      assert program(context) == {0, ""}
      assert valid!(context) == public

      File.chmod!(context.key, 0o600)
      assert {65, output} = program(context)
      assert output =~ "wrong_mode"
      refute File.exists?(context.public)
    end

    test "does not call a key damaged that Teals could not load", context do
      # The modules without the native library.
      teals = Path.join(context.tmp_dir, "teals")
      File.mkdir!(teals)
      File.ln_s!(Application.app_dir(:teals, "ebin"), Path.join(teals, "ebin"))

      assert {1, output} = program(context, teals)
      assert output =~ "Could not make a key: teals_unavailable.\n"
      assert names(Path.dirname(context.key)) == []

      assert {0, _} = run(context)
      before = file(context.key)
      assert {1, output} = program(context, teals)
      assert output =~ "Could not load the key: teals_unavailable.\n"
      refute output =~ "damaged"
      assert file(context.key) == before
      refute File.exists?(context.public)
    end
  end
end
