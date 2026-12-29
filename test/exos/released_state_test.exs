defmodule ExOS.ReleasedStateTest do
  @moduledoc "`scripts/released_state.exs` in a repository of its own."
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("scripts/released_state.exs")
  @core "state.json"
  @key "checkpoint-key.state.json"
  @provider "providers/exos-incus/state.json"

  setup %{tmp_dir: tmp} do
    git(tmp, ["init", "--quiet"])
    File.mkdir_p!(Path.join(tmp, "providers/exos-incus"))
    for file <- [@core, @key, @provider], do: write(tmp, file, %{"1" => "a"})
    :ok
  end

  # Neither the configuration of the user nor the repository around the test counts.
  defp git(tmp, arguments) do
    identity = ["-c", "user.name=test", "-c", "user.email=test@example.invalid"]
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]
    assert {_, 0} = System.cmd("git", identity ++ arguments, cd: tmp, env: env)
  end

  defp release(tmp, tag) do
    git(tmp, ["add", "."])
    git(tmp, ["commit", "--quiet", "--message", tag])
    git(tmp, ["tag", tag])
  end

  defp write(tmp, file, content), do: File.write!(Path.join(tmp, file), JSON.encode!(content))

  defp check(tmp), do: System.cmd("elixir", [@script], cd: tmp, stderr_to_stdout: true)

  test "there is nothing to compare before the first release", %{tmp_dir: tmp} do
    release(tmp, "draft-1")
    write(tmp, @core, %{"1" => "b"})
    assert {"There is no release tag" <> _, 0} = check(tmp)
  end

  test "a version may be added, and changed until it is released", %{tmp_dir: tmp} do
    # Not a record, so it may change.
    write(tmp, "every-state.json", %{"1" => "a"})
    release(tmp, "v0.1.0")
    write(tmp, "every-state.json", %{"1" => "b"})
    write(tmp, @core, %{"1" => "a", "2" => "b"})
    assert check(tmp) == {"The state versions of v0.1.0 are unchanged in 3 files.\n", 0}
    # From another directory too.
    assert check(Path.join(tmp, "providers/exos-incus")) == check(tmp)
    write(tmp, @core, %{"1" => "a", "2" => "c"})
    assert {_, 0} = check(tmp)
  end

  test "each line of the release has to stay in each file", %{tmp_dir: tmp} do
    for file <- [@core, @key, @provider], do: write(tmp, file, %{"1" => "a", "2" => "b"})
    release(tmp, "v0.1.0")
    write(tmp, @core, %{"1" => "a", "2" => "c", "3" => "d"})
    write(tmp, @key, %{"1" => "a"})
    File.rm!(Path.join(tmp, @provider))

    assert {output, 1} = check(tmp)

    assert output |> String.split("\n", trim: true) |> Enum.map(&hd(String.split(&1, ". "))) ==
             [
               "#{@key}: version 2 of v0.1.0 is missing",
               "#{@provider}: version 1 of v0.1.0 is missing",
               "#{@provider}: version 2 of v0.1.0 is missing",
               "#{@core}: version 2 of v0.1.0 is changed"
             ]
  end

  test "the latest release is the one with the highest version", %{tmp_dir: tmp} do
    release(tmp, "v0.9.0")

    # Each has another line, and the tags are not made in order.
    for {tag, digest} <- [{"v0.10.0", "b"}, {"v0.10.0-rc.1", "c"}, {"v0.9.1", "d"}] do
      write(tmp, @core, %{"1" => "a", "2" => digest})
      release(tmp, tag)
    end

    assert {output, 1} = check(tmp)
    assert output =~ "version 2 of v0.10.0 is changed"
    write(tmp, @core, %{"1" => "a", "2" => "b"})
    assert {_, 0} = check(tmp)
  end
end
