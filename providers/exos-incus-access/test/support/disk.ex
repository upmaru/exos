defmodule ExOS.IncusAccess.Disk do
  @moduledoc "State directories for tests, and stops in the middle of an operation."

  @doc "A private directory in the temporary one of the test, and the user that owns it."
  def state(tmp) do
    directory = Path.join(tmp, "state")
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    {directory, File.stat!(directory).uid}
  end

  @doc "Puts `directory` in the place of `other`, with the same modes."
  def copy(directory, other) do
    File.rm_rf!(other)
    File.cp_r!(directory, other)

    # The copy of a directory does not have its mode.
    for path <- [directory | Path.wildcard(Path.join(directory, "**"), match_dot: true)],
        do: File.chmod!(Path.join(other, relative(path, directory)), File.stat!(path).mode)
  end

  defp relative(directory, directory), do: ""
  defp relative(path, directory), do: Path.relative_to(path, directory)

  @doc "Every file and directory below `directory` with its type, mode and content."
  def snapshot(directory) do
    for path <- directory |> Path.join("**") |> Path.wildcard(match_dot: true), into: %{} do
      %{type: type, mode: mode} = File.lstat!(path)
      content = if type == :regular, do: read(path)
      {Path.relative_to(path, directory), {type, mode, content}}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> content
      error -> error
    end
  end

  @doc "The names of the operations of `fun`, which gets `done`."
  def operations(fun) do
    {:ok, names} = Agent.start_link(fn -> [] end)
    fun.(fn name -> Agent.update(names, &[name | &1]) end)
    names |> Agent.get(& &1) |> Enum.reverse()
  end

  @doc """
  Runs `fun` in a process that is killed right after its operation number `count`. A killed
  process cleans nothing up, like a program that lost its power.
  """
  def stopped(count, fun) do
    counter = :counters.new(1, [])

    done = fn _ ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == count, do: Process.exit(self(), :kill)
    end

    {pid, monitor} = spawn_monitor(fn -> fun.(done) end)
    receive do: ({:DOWN, ^monitor, :process, ^pid, reason} -> :killed = reason)
  end
end
