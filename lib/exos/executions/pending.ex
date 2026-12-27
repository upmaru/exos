defmodule ExOS.Executions.Pending do
  @moduledoc """
  One process for each recorded governed write, from its receipt to its end.

  It resolves the plan, asks for the approval and waits for the decision until the request
  expires. An approved write runs here, so a caller that disconnects cancels nothing. ExOS
  stores the input only sealed, so this process has the only copy that can run. A write
  that loses it never starts. `ExOS.Capability.Runtime` ends those at the next start.
  """
  use GenServer, restart: :temporary

  alias ExOS.Capability.{Approvals, Audit}
  alias ExOS.{Dispatcher, Executions}
  alias __MODULE__.{Names, Supervisor}

  @per_principal 16
  @refused {:error, :approval_refused}

  @doc """
  Starts the write and returns once somebody has been asked for a decision, or once the
  execution has ended without that.
  """
  @spec start(map(), map(), map()) :: :ok
  def start(a, step, execution) do
    state = %{
      caller: Map.take(a, [:gateway, :principal, :target, :scopes]),
      step: step,
      execution: Map.take(execution, [:id, :deadline]),
      plan: nil,
      timer: nil
    }

    case DynamicSupervisor.start_child(Supervisor, {__MODULE__, state}) do
      {:ok, _} ->
        settled(execution.id)

      _ ->
        Audit.reject(state.caller, step.operation_id, execution.id, :limit_exceeded)
        _ = Executions.close(execution.id, "limit_exceeded")
        :ok
    end
  catch
    # The runtime is restarting. It may have looked for lost writes before this one.
    :exit, _ ->
      _ = Executions.close(execution.id, "restarted")
      :ok
  end

  @doc "Waits until a write has its approval request or has ended."
  @spec settled(String.t()) :: :ok
  def settled(id) do
    # The process answers once it has asked.
    with [{pid, _}] <- Registry.lookup(Names, id), do: GenServer.call(pid, :settled, :infinity)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Decides a waiting write as `approver`. Approving starts it. The refusal does not say
  whether the write is unknown, no longer waiting, or not for this caller to decide.

  No route calls this yet.
  """
  @spec decide(String.t(), map(), %{
          step_id: String.t(),
          plan_sha256: String.t(),
          decision: :approve | :deny
        }) :: {:ok, :approve | :deny} | {:error, atom()}
  def decide(id, approver, decision) do
    case Registry.lookup(Names, id) do
      [{pid, _}] -> GenServer.call(pid, {:decide, approver, decision}, :infinity)
      [] -> @refused
    end
  catch
    :exit, _ -> @refused
  end

  def start_link(state), do: GenServer.start_link(__MODULE__, state)

  @impl true
  def init(%{caller: caller, execution: %{id: id, deadline: deadline}} = state) do
    owner = {caller.gateway, caller.principal}
    {:ok, _} = Registry.register(Names, id, owner)

    # Counted after registering, so writes that start together cannot exceed the limit.
    if Registry.count_select(Names, [{{:_, :_, owner}, [], [true]}]) <= @per_principal,
      do: {:ok, expire_at(state, deadline), {:continue, :propose}},
      else: {:stop, :shutdown}
  end

  @impl true
  def handle_continue(:propose, %{caller: caller, step: step, execution: execution} = state) do
    case Dispatcher.propose_recorded(caller, step, execution) do
      {:ok, %{result: plan}} -> {:noreply, expire_at(%{state | plan: plan}, plan.expires_at)}
      {:error, %{reason: reason}} -> finish(state, reason)
    end
  end

  def handle_continue(:run, %{caller: caller, step: step, execution: execution} = state) do
    case Dispatcher.dispatch_approved(caller, step, execution.id) do
      {:ok, _} -> {:stop, :normal, state}
      {:error, %{reason: reason}} -> finish(state, reason)
    end
  end

  @impl true
  def handle_call(:settled, _from, state), do: {:reply, :ok, state}

  def handle_call({:decide, approver, decision}, _from, %{plan: plan, step: step} = state) do
    result =
      if decision.step_id == step.step_id,
        do: Approvals.decide(approver, plan, decision.decision, decision.plan_sha256),
        else: {:error, :approval_required}

    case result do
      {:ok, :approve} -> {:reply, result, state, {:continue, :run}}
      # The denial has ended the write.
      {:ok, :deny} -> {:stop, :normal, result, state}
      {:error, code} when code in [:approval_required, :unavailable] -> {:reply, @refused, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info(:expired, state), do: finish(state, "expired")
  def handle_info(_, state), do: {:noreply, state}

  # Keeps the input and the plan out of crash reports.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp expire_at(state, at) do
    if state.timer, do: Process.cancel_timer(state.timer)
    left = max(at - System.os_time(:millisecond), 0)
    %{state | timer: Process.send_after(self(), :expired, left)}
  end

  # The journal could not record what happened, so nothing did. The write ends when its
  # time runs out.
  defp finish(state, nil), do: {:noreply, state}

  # One that did start has its outcome already, which this does not change.
  defp finish(state, reason) do
    _ = Executions.close(state.execution.id, reason)
    {:stop, :normal, state}
  end
end
