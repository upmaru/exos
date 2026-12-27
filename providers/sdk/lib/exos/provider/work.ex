defmodule ExOS.Provider.Work do
  @moduledoc false
  # Runs a request's work outside the request's process, so that a caller who
  # disconnects cannot interrupt it, and bounds how much runs at once.
  require Logger

  # What a caller waits beyond the deadline for work that is recording its end.
  @grace 2_000

  @doc "Runs `fun` under the supervisor and waits for its value."
  def run(supervisor, timeout, fun) do
    {caller, ref} = {self(), make_ref()}

    task = fn ->
      # A process that a handler linked to its own can die without ending the record.
      Process.flag(:trap_exit, true)
      send(caller, {ref, fun.()})
    end

    case Task.Supervisor.start_child(supervisor, task, shutdown: :brutal_kill) do
      {:ok, pid} -> await(ref, Process.monitor(pid), timeout + @grace)
      {:error, :max_children} -> {:error, :busy}
    end
  end

  defp await(ref, monitor, timeout) do
    receive do
      {^ref, value} ->
        Process.demonitor(monitor, [:flush])
        {:ok, value}

      {:DOWN, ^monitor, _, _, _} ->
        # The value, if any, was sent before the process ended.
        receive do
          {^ref, value} -> {:ok, value}
        after
          0 -> {:error, :crashed}
        end
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc """
  Runs `fun` in a process that is killed after `timeout`. A crash is logged by its
  exception's name only, because its message and stack can hold a request's contents.
  """
  def within(timeout, fun) do
    {parent, ref} = {self(), make_ref()}

    # Linked, so that work ends with the process that waits for it.
    {pid, monitor} =
      :erlang.spawn_opt(fn -> send(parent, {ref, capture(fun)}) end, [:link, :monitor])

    receive do
      {^ref, value} ->
        Process.demonitor(monitor, [:flush])
        value

      {:DOWN, ^monitor, _, _, _} ->
        {:error, :crashed}
    after
      timeout ->
        Process.unlink(pid)
        Process.exit(pid, :kill)
        receive(do: ({:DOWN, ^monitor, _, _, _} -> :ok))

        receive do
          {^ref, value} -> value
        after
          0 -> {:error, :timeout}
        end
    end
  end

  defp capture(fun) do
    {:ok, fun.()}
  rescue
    exception ->
      Logger.error("A provider callback raised #{inspect(exception.__struct__)}")
      {:error, :crashed}
  catch
    kind, _ ->
      Logger.error("A provider callback ended with #{kind}")
      {:error, :crashed}
  end
end
