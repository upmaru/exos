defmodule ExOS.Executions.Unsent do
  @moduledoc """
  Ends an execution that has not started, so that it never will. This is the only way to
  end one. Everything here runs inside a write of the journal writer.

  An approval request that is still open closes in the same write.
  """
  import ExOS.Executions.Execution, only: [is_unstarted: 1]

  alias ExOS.Capability.{Approval, Approvals}
  alias ExOS.Executions.Execution
  alias ExOS.Journal
  alias ExOS.Journal.Projection

  @type result :: {:ok, Execution.t()} | {:error, term()}

  @doc "Ends the execution for `reason`. One that started or ended already stays as it is."
  @spec finish(Execution.t(), String.t(), integer()) :: result()
  def finish(%Execution{current_state: state} = execution, reason, now)
      when is_unstarted(state) do
    with {:ok, _} <- close_request(execution, now) do
      kind = "execution_not_submitted"
      metadata = Map.merge(metadata(execution), given(reason))
      attrs = Map.take(execution, [:gateway, :principal, :target])
      attrs = Map.merge(attrs, %{kind: kind, metadata: metadata})
      attrs = Journal.Namespace.put(attrs, execution.namespace)
      append = fn -> Journal.append_in_transaction(attrs, now) end

      with {:ok, {ended, _}} <- Projection.move(execution, kind, metadata, append),
           do: {:ok, ended}
    end
  end

  def finish(execution, _, _), do: {:ok, execution}

  @doc "The same for the write that waits for this approval, if there is one."
  @spec finish_waiting(String.t(), String.t(), integer()) :: result() | {:ok, nil}
  def finish_waiting(approval_id, reason, now) do
    case Projection.checked(Execution, approval_id) do
      nil -> {:ok, nil}
      execution -> finish(execution, reason, now)
    end
  end

  @doc "Ends the execution if it is too late for it to start."
  @spec expire(Execution.t(), integer()) :: result()
  def expire(execution, now) do
    if expired?(execution, now), do: finish(execution, "expired", now), else: {:ok, execution}
  end

  defp expired?(%{current_state: "recorded", deadline: deadline}, now), do: deadline <= now

  # The request never expires after the deadline.
  defp expired?(%{current_state: "awaiting_approval", id: id}, now),
    do: Projection.checked(Approval, id).expires_at <= now

  defp expired?(_, _), do: false

  defp close_request(%{current_state: "awaiting_approval"} = execution, now) do
    case Projection.checked(Approval, execution.id) do
      %{current_state: "pending"} = approval ->
        Approvals.close(approval, execution, execution.operation_id, now)

      approval ->
        {:ok, approval}
    end
  end

  defp close_request(_, _), do: {:ok, nil}

  defp metadata(e),
    do: %{"execution_id" => e.id, "step_id" => e.step_id, "deadline" => e.deadline}

  # An entry without a reason means that the time ran out.
  defp given("expired"), do: %{}
  defp given(reason), do: %{"reason" => reason}
end
