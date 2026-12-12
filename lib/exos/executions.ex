defmodule ExOS.Executions do
  @moduledoc """
  Durable single-step intake. Only a host-configured exact operation, version
  and input may be recorded. No grants are installed by default. The receipt
  does not authorize a provider call or store raw arguments in the journal.
  """

  alias ExOS.Admission.Admitted
  alias ExOS.Executions.{Execution, Submission}
  alias ExOS.{Journal, Repo, UUIDv7}

  def submit(%Admitted{assertion: assertion} = admission, body) do
    with {:ok, step} <- Submission.parse(body),
         :ok <- protocol(assertion) do
      Journal.Writer.run(fn -> record(admission, step) end)
    end
  end

  def fetch(%Admitted{assertion: assertion}, id) do
    with :ok <- protocol(assertion),
         {:ok, ^id} <- UUIDv7.cast(id) do
      Journal.Writer.run(fn -> lookup(assertion, id) end)
    else
      {:error, _} = error -> error
      _ -> {:error, :execution_not_found}
    end
  end

  defp lookup(assertion, id) do
    now = System.system_time(:millisecond)

    with :ok <- can_read(assertion, grants(assertion)),
         :ok <- check_clock(now),
         %Execution{} = execution <-
           Repo.get_by(Execution,
             id: id,
             gateway: assertion.gateway,
             target: assertion.target,
             principal: assertion.principal
           ) do
      current(execution, now)
    else
      {:error, _} = error -> error
      _ -> {:error, :execution_not_found}
    end
  end

  defp protocol(%{api_version: "1", generation: nil}), do: :ok
  defp protocol(_), do: {:error, :unsupported_execution_api}

  defp grants(a) do
    :exos
    |> Application.get_env(__MODULE__, %{})
    |> Map.get({a.gateway, a.principal, a.target}, %{})
  end

  defp can_read(a, grants) do
    if "executions.read" in a.scopes and Map.get(grants, :read_own) == true,
      do: :ok,
      else: {:error, :execution_forbidden}
  end

  defp record(%Admitted{assertion: a, journal_sequence: sequence}, step) do
    grants = grants(a)
    now = System.system_time(:millisecond)

    with :ok <- can_read(a, grants),
         :ok <- check_clock(now) do
      case Repo.get_by(Execution, gateway: a.gateway, dispatch_id: step.dispatch_id) do
        nil -> create(a, sequence, step, grants, now)
        execution -> recover(execution, a, now)
      end
    end
  end

  defp check_clock(now) do
    skew = Application.fetch_env!(:exos, ExOS.Admission) |> Keyword.fetch!(:skew_ms)

    case Journal.latest_recorded_at() do
      {:ok, last} when is_integer(last) and last > now + skew -> {:error, :clock_unreliable}
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp recover(execution, a, now) do
    if execution.principal == a.principal and execution.target == a.target and
         execution.request_sha256 == a.body.sha256 do
      current(execution, now)
    else
      {:error, :dispatch_conflict}
    end
  end

  # Expiry is terminal. Persist the observation with its event so a clock
  # correction cannot resurrect a receipt that a caller saw close.
  defp current(%Execution{stage: "recorded", deadline: deadline} = e, now) when deadline <= now do
    attrs = %{
      kind: "execution_not_submitted",
      gateway: e.gateway,
      principal: e.principal,
      target: e.target,
      metadata: %{"execution_id" => e.id, "step_id" => e.step_id, "deadline" => deadline}
    }

    case Journal.append_in_transaction(attrs, now) do
      {:ok, entry} ->
        changes =
          Ecto.Changeset.change(e, stage: "not_submitted", journal_sequence: entry.sequence)

        {:ok, Repo.update!(changes)}

      _ ->
        {:error, :journal_unavailable}
    end
  end

  defp current(execution, _now), do: {:ok, execution}

  defp create(a, sequence, step, grants, now) do
    allowed = {step.operation_id, step.contract_version, step.input}

    cond do
      a.deadline <= now ->
        {:error, :assertion_expired}

      "executions.submit" not in a.scopes or allowed not in Map.get(grants, :submit, []) ->
        {:error, :execution_forbidden}

      true ->
        persist(a, sequence, step, now)
    end
  end

  defp persist(a, sequence, step, now) do
    id = UUIDv7.generate()

    attrs = %{
      kind: "execution_recorded",
      gateway: a.gateway,
      principal: a.principal,
      target: a.target,
      metadata: %{
        "execution_id" => id,
        "admission_sequence" => sequence,
        "step_id" => step.step_id,
        "operation_id" => step.operation_id,
        "contract_version" => step.contract_version,
        "request_sha256" => a.body.sha256,
        "deadline" => a.deadline
      }
    }

    case Journal.append_in_transaction(attrs, now) do
      {:ok, entry} ->
        execution = %Execution{
          id: id,
          gateway: a.gateway,
          principal: a.principal,
          target: a.target,
          dispatch_id: step.dispatch_id,
          request_sha256: a.body.sha256,
          step_id: step.step_id,
          operation_id: step.operation_id,
          contract_version: step.contract_version,
          deadline: a.deadline,
          journal_sequence: entry.sequence
        }

        {:ok, Repo.insert!(execution)}

      _ ->
        {:error, :journal_unavailable}
    end
  end
end
