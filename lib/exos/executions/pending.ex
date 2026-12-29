defmodule ExOS.Executions.Pending do
  @moduledoc """
  One process for each recorded governed write, from its receipt to its end.

  It resolves the plan, asks for the approval and waits for the decision until the request
  expires. An approved write runs here, so a caller that disconnects cancels nothing. ExOS
  stores the input only sealed, so this process has the only copy that can run. A write
  that loses it never starts. `ExOS.Capability.Runtime` ends those at the next start.
  """
  use GenServer, restart: :temporary
  require Logger

  alias ExOS.Capability.{Approval, Audit}
  alias ExOS.{Dispatcher, Executions, Repo}
  alias ExOS.Executions.Decision
  alias __MODULE__.{Names, Supervisor}

  @per_principal 16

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
      resolved: nil,
      timer: nil,
      run: nil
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
  Decides a write as the signed caller `a`. Approving starts it. The process that waits
  has the plan, so it decides. Without one the write has ended or can never run.
  """
  @spec decide(map(), String.t(), Decision.t()) ::
          {:ok, :approve | :deny} | {:error, atom() | Decision.refusal()}
  def decide(a, id, decision) do
    with pid when is_pid(pid) <- asking(id), {:answer, answer} <- ask(pid, a, decision) do
      answer
    else
      _ -> Decision.decide(a, id, decision, nil)
    end
  rescue
    exception ->
      # Only the type, because a message can quote statement parameters.
      Logger.error("Decision failed with #{inspect(exception.__struct__)}")
      {:error, :journal_unavailable}
  end

  # A process that still resolves its plan would only delay the refusal.
  defp asking(id) do
    with {:ok, ^id} <- ExOS.UUIDv7.cast(id),
         %Approval{} <- Repo.get(Approval, id),
         [{pid, _}] <- Registry.lookup(Names, id),
         do: pid
  end

  defp ask(pid, a, decision) do
    {:answer, GenServer.call(pid, {:decide, a, decision}, :infinity)}
  catch
    # It has ended. If it recorded the decision before, the journal has it.
    :exit, _ -> :gone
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
    case quietly(fn -> Dispatcher.propose_recorded(caller, step, execution) end) do
      {:ok, %{result: %{plan: plan, resolved: resolved}}} ->
        {:noreply, expire_at(%{state | plan: plan, resolved: resolved}, plan.expires_at)}

      {:error, %{reason: reason}} ->
        finish(state, reason)
    end
  end

  @impl true
  def handle_call(:settled, _from, state), do: {:reply, :ok, state}

  def handle_call({:decide, a, decision}, _from, %{execution: %{id: id}} = state) do
    answer = quietly(fn -> Decision.decide(a, id, decision, state.plan) end)

    case answer do
      # Also after an answer that got lost, but never twice.
      {:ok, :approve} when is_nil(state.run) ->
        {:reply, answer, %{state | run: start_run(state)}}

      # These have ended the write.
      {:ok, :deny} ->
        {:stop, :normal, answer, state}

      {:error, %{code: code}} when code in [:approval_closed, :plan_not_allowed] ->
        {:stop, :normal, answer, state}

      _ ->
        {:reply, answer, state}
    end
  end

  # Outside this process, so that another decision gets its answer while the write runs.
  defp start_run(%{caller: caller, step: step, execution: %{id: id}, resolved: resolved}) do
    run = fn -> Dispatcher.dispatch_approved(caller, step, id, resolved) end
    Task.async(fn -> quietly(run) end).ref
  end

  @impl true
  def handle_info({run, result}, %{run: run} = state) when is_reference(run) do
    Process.demonitor(run, [:flush])
    state = %{state | run: :done}

    case result do
      {:ok, _} -> {:stop, :normal, state}
      # The time may have run out meanwhile.
      {:error, %{reason: nil}} -> {:noreply, expire_at(state, state.plan.expires_at)}
      {:error, %{reason: reason}} -> finish(state, reason)
    end
  end

  # What runs has its own limit, and is checked against the expiry at its admission.
  def handle_info(:expired, %{run: run} = state) when is_reference(run), do: {:noreply, state}
  def handle_info(:expired, state), do: finish(state, "expired")
  def handle_info(_, state), do: {:noreply, state}

  # An exception and its stack trace can hold the arguments of a function, and so the input
  # and the plan. The process still ends, but its reason says only what kind of error it was.
  defp quietly(fun) do
    fun.()
  rescue
    error -> exit({:write_failed, error.__struct__})
  catch
    _, _ -> exit(:write_failed)
  end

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
