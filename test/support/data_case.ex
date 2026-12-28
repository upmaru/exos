defmodule ExOS.DataCase do
  @moduledoc """
  Tests that touch the repository. The journal writer runs in its own process, so
  database tests are synchronous and share the sandbox connection.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias ExOS.Capability.Budget

  using do
    quote do
      import Ecto.Query
      import ExOS.DataCase
      import ExOS.GatewayFixtures
      alias ExOS.Repo
    end
  end

  setup tags do
    pid = Sandbox.start_owner!(ExOS.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  def dispatch_limits(overrides) do
    previous = Application.fetch_env(:exos, Budget)
    {:ok, limits} = Budget.limits()

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:exos, Budget, value)
        :error -> Application.delete_env(:exos, Budget)
      end
    end)

    Application.put_env(:exos, Budget, Map.merge(limits, overrides))
  end

  @doc """
  Runs `fun`, which stops processes, while no process is in the middle of a query. The
  tests share one connection, and it is lost if the process that uses it is killed.
  """
  def between_queries(fun), do: ExOS.Repo.checkout(fun)

  @doc "Runs a change while the dispatch task is queued at the journal writer."
  def queue_dispatch(dispatch, change) do
    writer = Process.whereis(ExOS.Journal.Writer)
    :ok = :sys.suspend(writer)

    try do
      task = Task.async(dispatch)
      wait_for_intent(writer, task.pid, 200)
      change.()
      task
    after
      :sys.resume(writer)
    end
  end

  @doc "Waits until `pid` has a job queued at a suspended writer."
  def wait_for_intent(_, _, 0), do: flunk("dispatch did not reach the journal writer")

  def wait_for_intent(writer, pid, attempts) do
    {:messages, messages} = Process.info(writer, :messages)

    unless Enum.any?(messages, &match?({:"$gen_call", {^pid, _}, _}, &1)) do
      Process.sleep(5)
      wait_for_intent(writer, pid, attempts - 1)
    end
  end
end
