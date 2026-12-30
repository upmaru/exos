defmodule ExOS.Executions do
  @moduledoc """
  Durable single-step intake. A newly recorded capability step also passes
  through the shared dispatcher. Retries can recover only receipt metadata.

  The host configuration lists the exact inputs that a caller may submit. A governed
  operation needs no entry for its caller there. The caller's signed scopes and the
  deployment policy decide, and the input is checked before anything is recorded.
  `ExOS.Providers.Reads` checks a read and `ExOS.Executions.Write` a write. A write then
  waits for a decision in `ExOS.Executions.Pending`.
  """

  import Ecto.Query

  alias ExOS.Admission.Admitted
  alias ExOS.{Capability, Dispatcher, Journal, Repo, UUIDv7}
  alias ExOS.Capability.{Approval, Governance, Namespace}
  alias ExOS.Executions.{Decision, Execution, Pending, Submission, Unsent, Write}
  alias ExOS.Journal.{Content, Projection, Retention, Visibility}
  alias ExOS.Providers.Reads

  @typedoc """
  A governed operation that was refused before anything was recorded. `evidence` is for the
  journal. `projects` and `more` are for the caller alone.
  """
  @type refusal :: %{
          required(:code) => :execution_forbidden | :invalid_input | :project_required,
          required(:evidence) => map(),
          optional(:projects) => [String.t(), ...],
          optional(:more) => boolean()
        }

  @spec submit(Admitted.t(), map()) :: {:ok, Execution.t()} | {:error, atom() | refusal()}
  def submit(%Admitted{assertion: assertion} = admission, body) do
    with {:ok, step} <- Submission.parse(body),
         :ok <- protocol(assertion) do
      case intake(admission, step, prepare(assertion, step)) do
        {:ok, {:dispatch, execution, work}} ->
          dispatch(admission, execution, step, work)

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

  # Outside the writer, because checking an input can take a second. The result only counts
  # for a new receipt: an existing one can be recovered whatever the policy says now. It is
  # a read, `:write`, a refusal, or `nil` for an operation that the host has to list, and
  # the namespace of what will be recorded.
  defp prepare(a, step) do
    cond do
      write = Write.contract(a.target, step) -> prepare_write(a, step, write)
      Capability.operation_id?(step.operation_id) -> listed(a, step)
      true -> prepare_read(a, step)
    end
  end

  defp listed(a, step), do: {nil, Namespace.named(a.target, step.operation_id, step.input)}

  defp prepare_write(a, step, {descriptor, _} = contract) do
    case Write.check(a, step, contract) do
      :ok -> {:write, Namespace.of(descriptor, step.input)}
      {:error, refusal} -> {refusal, nil}
    end
  end

  defp prepare_read(a, step) do
    case Reads.prepare(caller(a), step.operation_id, step.contract_version, step.input) do
      {:ok, read} -> {read, read.request.namespace}
      {:error, %{code: :unknown}} -> listed(a, step)
      # The same answer as for an operation that does not exist.
      {:error, %{code: :unavailable} = refusal} -> {%{refusal | code: :execution_forbidden}, nil}
      {:error, refusal} -> {refusal, nil}
    end
  end

  defp caller(a), do: Map.take(a, [:gateway, :principal, :target, :scopes])

  @doc "The namespace for the entry of a submission that was refused with this body."
  @spec refused_namespace(Admitted.t(), term()) :: Namespace.t()
  def refused_namespace(%Admitted{assertion: a}, body) do
    case Submission.parse(body) do
      {:ok, step} -> Namespace.refused(a.target, step.operation_id, step.input)
      _ -> :unknown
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
  defp intake(admission, step, work) do
    record = fn request ->
      Journal.Writer.run(fn -> record(admission, step, work, request) end)
    end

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
  defp dispatch(%Admitted{assertion: a} = admission, execution, step, %Reads{} = read) do
    case Dispatcher.dispatch_read(caller(a), read, step.nonce, execution.id, a.deadline) do
      {:error, %{code: :journal_unavailable}} -> {:error, :journal_unavailable}
      {:error, _} -> recorded(admission, execution.id)
      {:ok, %{result: result}} -> release_read(admission, execution, result)
    end
  end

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

  # An admitted read completes under the policy that admitted it, so only time can end it.
  defp release_read(%Admitted{assertion: a} = admission, execution, result) do
    with {:ok, receipt} <- recorded(admission, execution.id) do
      if a.deadline > System.os_time(:millisecond),
        do: {:ok, %{receipt | result: result}},
        else: {:error, :execution_not_readable}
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

  @doc """
  Records an approver's decision on a governed write that waits. A repeated decision gets
  the first answer again. The answer says nothing about the write itself.
  """
  @spec decide(Admitted.t(), String.t(), map()) ::
          {:ok, %{execution_id: String.t(), step_id: String.t(), decision: atom()}}
          | {:error, atom() | Decision.refusal()}
  def decide(%Admitted{assertion: assertion}, id, body) do
    with {:ok, decision} <- Decision.parse(body),
         :ok <- protocol(assertion),
         {:ok, choice} <- Pending.decide(assertion, id, decision) do
      {:ok, %{execution_id: id, step_id: decision.step_id, decision: choice}}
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

  @doc """
  Whether the signed caller may read its own governed executions, without the own-history
  grant that `readable?/1` asks for. It always may if it has any. If it has none, the
  policy has to name it, and it can then follow what it will submit.
  """
  def governed_readable?(assertion) do
    protocol(assertion) == :ok and "executions.read" in assertion.scopes and
      (governed_history?(assertion) or Governance.named?(assertion))
  end

  defp governed_history?(assertion) do
    Execution
    |> where(gateway: ^assertion.gateway, principal: ^assertion.principal)
    |> where(target: ^assertion.target)
    |> Visibility.governed()
    |> Repo.exists?()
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
  defp record(%Admitted{assertion: a} = admission, step, work, request) do
    now = System.os_time(:millisecond)

    with :ok <- check_clock(now) do
      case Projection.dispatch(a.gateway, step.dispatch_id) do
        nil -> create(admission, step, work, request, now)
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

  defp permitted(a, _, work, _) do
    cond do
      ["executions.submit", "executions.read"] -- a.scopes != [] -> {:error, :execution_forbidden}
      governed(work) -> :ok
      true -> {:error, work}
    end
  end

  # The kind of governed work, or `nil` for a refusal and for any other operation.
  defp governed(:write), do: "write"
  defp governed(%Reads{}), do: "read"
  defp governed(_), do: nil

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

  defp create(%{assertion: %{deadline: deadline}}, _, _, _, now) when deadline <= now,
    do: {:error, :assertion_expired}

  defp create(%{assertion: a} = admission, step, {work, namespace}, request, now) do
    grants = grants(a)

    with :ok <- permitted(a, step, work, grants),
         {:ok, sealed} <- request(request),
         {:ok, execution} <-
           persist(admission, step, {sealed, governed(work), namespace}, now) do
      {:ok, next(execution, a, step, work, grants)}
    end
  end

  defp request({:error, _} = refusal), do: refusal
  defp request(sealed), do: {:ok, sealed}

  # What follows once the receipt has committed.
  defp next(execution, _, _, :write, _), do: {:await, execution}
  defp next(execution, _, _, %Reads{} = read, _), do: {:dispatch, execution, read}

  defp next(execution, a, step, nil, grants) do
    if Capability.operation_id?(step.operation_id),
      do: {:dispatch, execution, binding(a, step, grants)},
      else: execution
  end

  defp persist(admission, step, {request, governed, namespace}, now) do
    %{assertion: a, journal_sequence: sequence} = admission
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
    receipt = if governed, do: Map.put(receipt, "governed", governed), else: receipt
    attrs = Map.take(a, [:gateway, :principal, :target])
    submitted = Map.merge(attrs, %{kind: "request", metadata: metadata, content: request})
    recorded = Map.merge(attrs, %{kind: "execution_recorded", metadata: receipt})
    append = &(&1 |> Journal.Namespace.put(namespace) |> Journal.append_in_transaction(now))

    with {:ok, _} <- append.(submitted), {:ok, _} <- append.(recorded) do
      {:ok, Repo.insert!(Projection.load(Execution, id))}
    else
      {:error, :reader_key_changed} = changed -> changed
      _ -> {:error, :journal_unavailable}
    end
  end
end
