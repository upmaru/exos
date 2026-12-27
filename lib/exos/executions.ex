defmodule ExOS.Executions do
  @moduledoc """
  Durable single-step intake. A newly recorded capability step also passes
  through the shared dispatcher. Retries can recover only receipt metadata.

  A governed write takes another way in. The host lists no input and no approval for it.
  `ExOS.Executions.Write` checks it before it is recorded, and it then waits for a decision
  in `ExOS.Executions.Pending`.
  """

  import Ecto.Query

  alias ExOS.Admission.Admitted
  alias ExOS.{Capability, Dispatcher, Journal, Repo, UUIDv7}
  alias ExOS.Capability.Approval
  alias ExOS.Executions.{Execution, Pending, Submission, Unsent, Write}
  alias ExOS.Journal.{Content, Projection, Retention, Visibility}

  def submit(%Admitted{assertion: assertion} = admission, body) do
    with {:ok, step} <- Submission.parse(body),
         :ok <- protocol(assertion) do
      case intake(admission, step) do
        {:ok, {:dispatch, execution, approval}} ->
          dispatch(admission, execution, step, approval)

        {:ok, {:await, execution}} ->
          :ok = Pending.start(assertion, step, execution)
          current(execution.id)

        # Another delivery of the same write is still being prepared.
        {:ok, %Execution{governed: "write", current_state: "recorded", id: id}} ->
          :ok = Pending.settled(id)
          current(id)

        result ->
          result
      end
    end
  end

  @doc "Ends an execution that has not started. One that did start is left alone."
  @spec close(String.t(), String.t()) :: :ok | {:error, atom()}
  def close(id, reason) do
    result =
      Journal.Writer.run(fn ->
        now = System.os_time(:millisecond)

        # The time may have run out first. Then that is the reason.
        with {:ok, execution} <- Unsent.expire(Projection.checked(Execution, id), now),
             do: Unsent.finish(execution, reason, now)
      end)

    with {:ok, _} <- result, do: :ok
  end

  @doc """
  Ends every governed write that has not started, also one that was approved. Call it at
  start, before anything is served: the input and the plan were only in memory.
  """
  @spec end_lost() :: :ok | {:error, atom()}
  def end_lost do
    case Journal.Writer.run(fn -> end_lost_batch() end) do
      {:ok, 64} -> end_lost()
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp end_lost_batch do
    now = System.os_time(:millisecond)

    lost =
      from x in Execution,
        where: x.governed == "write" and x.current_state in ["recorded", "awaiting_approval"],
        limit: 64,
        select: x.id

    end_each(Repo.all(lost), &Unsent.finish(&1, "restarted", now))
  end

  defp end_each(ids, finish) do
    Enum.reduce_while(ids, {:ok, length(ids)}, fn id, count ->
      case finish.(Projection.checked(Execution, id)) do
        {:ok, _} -> {:cont, count}
        error -> {:halt, error}
      end
    end)
  end

  defp current(id) do
    Journal.Writer.run(fn ->
      Unsent.expire(Projection.checked(Execution, id), System.os_time(:millisecond))
    end)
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
        recorded(admission, execution.id)

      {:ok, %{result: result}} ->
        with {:ok, receipt} <- recorded(admission, execution.id),
             true <- Dispatcher.readable?(caller, step, approval) and live?.() do
          {:ok, %{receipt | result: result}}
        else
          false -> {:error, :execution_not_readable}
          error -> error
        end
    end
  end

  # `execution_forbidden` would say that nothing is recorded.
  defp recorded(admission, id) do
    with {:error, code} when code in [:execution_forbidden, :execution_not_found] <-
           fetch(admission, id),
         do: {:error, :execution_not_readable}
  end

  defp authorized?(a, step, approval) do
    grants = grants(a)

    can_read?(a, grants) and can_submit?(a, step, grants) and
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
      Unsent.expire(execution, now)
    else
      {:error, _} = error -> error
      _ -> {:error, :execution_not_found}
    end
  end

  @doc "Whether the signed caller can currently read its own execution history."
  def readable?(assertion) do
    protocol(assertion) == :ok and can_read?(assertion, grants(assertion))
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

  defp can_read?(a, grants),
    do: "executions.read" in a.scopes and Map.get(grants, :read_own) == true

  # What is recorded comes before every permission, so a refusal says that nothing is.
  defp record(%Admitted{assertion: a} = admission, step, request) do
    now = System.os_time(:millisecond)

    with :ok <- check_clock(now) do
      case Projection.dispatch(a.gateway, step.dispatch_id) do
        nil -> create(admission, step, request, now)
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
    cond do
      execution.principal != a.principal or execution.target != a.target or
          execution.request_sha256 != a.body.sha256 ->
        {:error, :dispatch_conflict}

      # The host has no entry for the caller of a governed write.
      execution.governed && "executions.read" in a.scopes ->
        Unsent.expire(execution, now)

      can_read?(a, grants(a)) ->
        Unsent.expire(execution, now)

      true ->
        {:error, :execution_not_readable}
    end
  end

  @doc """
  Closes receipts that can no longer start. Without a caller who asks for them they would
  stay open, and retention keeps what is open.
  """
  def close_expired do
    now = System.os_time(:millisecond)

    case Journal.Writer.run(fn -> close_batch(now) end) do
      {:ok, count} when count >= 64 -> close_expired()
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp close_batch(now) do
    recorded =
      from x in Execution,
        where: x.current_state == "recorded" and x.deadline <= ^now,
        order_by: x.deadline,
        limit: 64,
        select: x.id

    waiting =
      from x in Execution,
        join: a in Approval,
        on: a.id == x.id,
        where: x.current_state == "awaiting_approval" and a.expires_at <= ^now,
        limit: 64,
        select: x.id

    # Expiry is terminal. The entry keeps a clock correction from reopening a receipt that
    # a caller saw close.
    with :ok <- check_clock(now),
         do: end_each(Repo.all(recorded) ++ Repo.all(waiting), &Unsent.expire(&1, now))
  end

  defp permitted(a, step, nil, grants) do
    if can_read?(a, grants) and can_submit?(a, step, grants),
      do: :ok,
      else: {:error, :execution_forbidden}
  end

  defp permitted(a, step, write, _), do: Write.check(a, step, write)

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

  defp create(%{assertion: %{deadline: deadline}}, _, _, now) when deadline <= now,
    do: {:error, :assertion_expired}

  defp create(%{assertion: a, journal_sequence: sequence}, step, request, now) do
    write = Write.contract(step)
    grants = grants(a)

    with :ok <- permitted(a, step, write, grants),
         {:ok, sealed} <- request(request),
         {:ok, execution} <- persist(a, sequence, step, {sealed, write}, now) do
      {:ok, next(execution, a, step, write, grants)}
    end
  end

  defp request({:error, _} = refusal), do: refusal
  defp request(sealed), do: {:ok, sealed}

  # What follows once the receipt has committed.
  defp next(execution, _, _, write, _) when is_map(write), do: {:await, execution}

  defp next(execution, a, step, nil, grants) do
    if Capability.operation_id?(step.operation_id),
      do: {:dispatch, execution, binding(a, step, grants)},
      else: execution
  end

  defp persist(a, sequence, step, {request, write}, now) do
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
    receipt = if write, do: Map.put(receipt, "governed", "write"), else: receipt
    attrs = Map.take(a, [:gateway, :principal, :target])
    submitted = Map.merge(attrs, %{kind: "request", metadata: metadata, content: request})
    recorded = Map.merge(attrs, %{kind: "execution_recorded", metadata: receipt})

    with {:ok, _} <- Journal.append_in_transaction(submitted, now),
         {:ok, _} <- Journal.append_in_transaction(recorded, now) do
      {:ok, Repo.insert!(Projection.load(Execution, id))}
    else
      {:error, :reader_key_changed} = changed -> changed
      _ -> {:error, :journal_unavailable}
    end
  end
end
