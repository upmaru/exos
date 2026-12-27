defmodule ExOS.Executions do
  @moduledoc """
  Durable single-step intake. A newly recorded capability step also passes
  through the shared dispatcher. Retries can recover only receipt metadata.
  """

  import Ecto.Query

  alias ExOS.Admission.Admitted
  alias ExOS.{Capability, Dispatcher, Journal, Repo, UUIDv7}
  alias ExOS.Executions.{Execution, Submission}
  alias ExOS.Journal.{Content, Projection, Retention, Visibility}

  def submit(%Admitted{assertion: assertion} = admission, body) do
    with {:ok, step} <- Submission.parse(body),
         :ok <- protocol(assertion),
         {:ok, {:dispatch, execution, approval}} <- intake(admission, step) do
      dispatch(admission, execution, step, approval)
    end
  end

  # Only a new receipt needs room and the sealed request. Without them an existing one
  # can still be recovered.
  defp intake(admission, step) do
    record = fn request -> Journal.Writer.run(fn -> record(admission, step, request) end) end

    with :ok <- Retention.ready(),
         {:error, :reader_key_unavailable} = refusal <-
           Content.with_sealed(admission.body, record) do
      record.(refusal)
    else
      {:error, :storage_low} = refusal -> record.(refusal)
      result -> result
    end
  end

  # The writer has committed the unique dispatch ID and released its
  # transaction. Only this request has the input and may start a worker.
  defp dispatch(%Admitted{assertion: a} = admission, execution, step, approval) do
    caller = Map.take(a, [:gateway, :principal, :target, :scopes])
    live? = fn -> authorized?(a, step, approval) and a.deadline > System.os_time(:millisecond) end

    case Dispatcher.dispatch_recorded(caller, step, execution.id, live?, approval) do
      {:error, %{code: :journal_unavailable}} ->
        {:error, :journal_unavailable}

      {:error, _} ->
        fetch(admission, execution.id)

      {:ok, %{result: result}} ->
        with {:ok, receipt} <- fetch(admission, execution.id),
             true <- Dispatcher.readable?(caller, step, approval) and live?.() do
          {:ok, %{receipt | result: result}}
        else
          false -> {:error, :execution_forbidden}
          error -> error
        end
    end
  end

  defp authorized?(a, step, approval) do
    grants = grants(a)

    can_read(a, grants) == :ok and can_submit?(a, step, grants) and
      binding(a, step, grants) == approval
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
    now = System.os_time(:millisecond)

    with {:ok, access} <- history(assertion),
         :ok <- check_clock(now),
         %Execution{} = execution <-
           Projection.checked(Execution, id),
         true <- Visibility.execution?(access, execution) do
      current(execution, now)
    else
      {:error, _} = error -> error
      _ -> {:error, :execution_not_found}
    end
  end

  @doc "Whether the signed caller can currently read its own execution history."
  def readable?(assertion) do
    protocol(assertion) == :ok and can_read(assertion, grants(assertion)) == :ok
  end

  @doc "What the signed caller may read at this moment: executions, approvals or both."
  @spec access(map()) ::
          {:ok, Visibility.t()} | {:error, :unsupported_execution_api | :execution_forbidden}
  def access(assertion) do
    with :ok <- protocol(assertion),
         {:error, :forbidden} <- Visibility.new(assertion),
         do: {:error, :execution_forbidden}
  end

  @doc "The same for a caller who may read executions. An approver alone may not."
  def history(assertion) do
    case access(assertion) do
      {:ok, %{operator: false, own: false}} -> {:error, :execution_forbidden}
      result -> result
    end
  end

  defp protocol(%{api_version: "1", generation: nil}), do: :ok
  defp protocol(_), do: {:error, :unsupported_execution_api}

  defp grants(a) do
    key = {a.gateway, a.principal, a.target}

    case Application.get_env(:exos, __MODULE__) do
      %{^key => grants} when is_map(grants) -> grants
      _ -> %{}
    end
  end

  defp can_read(a, grants) do
    if "executions.read" in a.scopes and Map.get(grants, :read_own) == true,
      do: :ok,
      else: {:error, :execution_forbidden}
  end

  defp record(%Admitted{assertion: a, journal_sequence: sequence}, step, request) do
    grants = grants(a)
    now = System.os_time(:millisecond)

    with :ok <- can_read(a, grants),
         :ok <- check_clock(now) do
      case Projection.dispatch(a.gateway, step.dispatch_id) do
        nil -> create(a, sequence, step, request, grants, now)
        :expired -> {:error, :dispatch_conflict}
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

  @doc """
  Closes receipts whose deadline passed before any work started. Without a caller who
  asks for them they would stay open, and retention keeps what is open.
  """
  def close_expired do
    now = System.os_time(:millisecond)

    case Journal.Writer.run(fn -> close_batch(now) end) do
      {:ok, 64} -> close_expired()
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp close_batch(now) do
    expired =
      from x in Execution,
        where: x.stage == "recorded" and x.deadline <= ^now,
        order_by: x.deadline,
        limit: 64,
        select: x.id

    with :ok <- check_clock(now) do
      ids = Repo.all(expired)
      close = &current(Projection.checked(Execution, &1), now)
      Enum.find_value(ids, {:ok, length(ids)}, &with({:ok, _} <- close.(&1), do: nil))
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

  defp can_submit?(a, step, grants) do
    allowed = {step.operation_id, step.contract_version, step.input}
    "executions.submit" in a.scopes and is_list(grants[:submit]) and allowed in grants.submit
  end

  # Only the host can associate a dispatch with an independent decision.
  # Approvals.consume also verifies the full plan and both principals.
  defp binding(a, step, grants) do
    dispatch = step.dispatch_id

    with true <- "executions.mutate" in a.scopes,
         %{approved: %{^dispatch => id}} <- grants,
         {:ok, ^id} <- UUIDv7.cast(id) do
      id
    else
      _ -> nil
    end
  end

  defp create(a, sequence, step, request, grants, now) do
    cond do
      a.deadline <= now ->
        {:error, :assertion_expired}

      not can_submit?(a, step, grants) ->
        {:error, :execution_forbidden}

      is_nil(step.nonce) ->
        {:error, :invalid_submission}

      match?({:error, _}, request) ->
        request

      true ->
        persist(a, sequence, step, request, now, binding(a, step, grants))
    end
  end

  defp persist(a, sequence, step, request, now, approval) do
    id = UUIDv7.generate()

    metadata = %{
      "execution_id" => id,
      "admission_sequence" => sequence,
      "dispatch_id" => step.dispatch_id,
      "step_id" => step.step_id,
      "operation_id" => step.operation_id,
      "contract_version" => step.contract_version
    }

    receipt = Map.merge(metadata, %{"request_sha256" => a.body.sha256, "deadline" => a.deadline})
    attrs = Map.take(a, [:gateway, :principal, :target])
    submitted = Map.merge(attrs, %{kind: "request", metadata: metadata, content: request})
    recorded = Map.merge(attrs, %{kind: "execution_recorded", metadata: receipt})

    with {:ok, _} <- Journal.append_in_transaction(submitted, now),
         {:ok, _} <- Journal.append_in_transaction(recorded, now) do
      receipt = Repo.insert!(Projection.load(Execution, id))

      if Capability.operation_id?(step.operation_id),
        do: {:ok, {:dispatch, receipt, approval}},
        else: {:ok, receipt}
    else
      {:error, :reader_key_changed} = changed -> changed
      _ -> {:error, :journal_unavailable}
    end
  end
end
