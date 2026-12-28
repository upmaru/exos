defmodule ExOS.Executions do
  @moduledoc """
  Durable single-step intake. A newly recorded capability step also passes
  through the shared dispatcher. Retries can recover only receipt metadata.

  The host configuration lists the exact inputs that a caller may submit. A read of a
  provider needs no entry there: `ExOS.Providers.Reads` decides from the caller's signed
  scopes and the deployment policy, and it checks the input before anything is recorded.
  """

  import Ecto.Query

  alias ExOS.Admission.Admitted
  alias ExOS.{Capability, Dispatcher, Journal, Repo, UUIDv7}
  alias ExOS.Executions.{Execution, Submission}
  alias ExOS.Journal.{Content, Projection, Retention, Visibility}
  alias ExOS.Providers.Reads

  @typedoc """
  A governed read that was refused before anything was recorded. `evidence` is for the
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
         :ok <- protocol(assertion),
         read = prepare(assertion, step),
         {:ok, {:dispatch, execution, work}} <- intake(admission, step, read) do
      dispatch(admission, execution, step, work)
    end
  end

  # Outside the writer, because checking an input can take a second. The result only counts
  # for a new receipt: an existing one can be recovered whatever the policy says now.
  defp prepare(a, step) do
    if Execution.governed?(step) do
      caller = caller(a)

      case Reads.prepare(caller, step.operation_id, step.contract_version, step.input) do
        {:ok, read} -> read
        {:error, %{code: :unknown}} -> nil
        # The same answer as for an operation that does not exist.
        {:error, %{code: :unavailable} = refusal} -> %{refusal | code: :execution_forbidden}
        {:error, refusal} -> refusal
      end
    end
  end

  defp caller(a), do: Map.take(a, [:gateway, :principal, :target, :scopes])

  # Only a new receipt needs room and the sealed request. Without them an existing one
  # can still be recovered.
  defp intake(admission, step, read) do
    record = fn request ->
      Journal.Writer.run(fn -> record(admission, step, read, request) end)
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
      {:error, _} -> fetch(admission, execution.id)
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

  # An admitted read completes under the policy that admitted it, so only time can end it.
  defp release_read(%Admitted{assertion: a} = admission, execution, result) do
    with {:ok, receipt} <- fetch(admission, execution.id) do
      if a.deadline > System.os_time(:millisecond),
        do: {:ok, %{receipt | result: result}},
        else: {:error, :execution_forbidden}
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

  @doc """
  Whether the signed caller has executions of provider operations. It may always read
  these, without the own-history grant that `readable?/1` asks for.
  """
  def governed_readable?(assertion) do
    protocol(assertion) == :ok and "executions.read" in assertion.scopes and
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

  defp can_read(a, grants) do
    if "executions.read" in a.scopes and Map.get(grants, :read_own) == true,
      do: :ok,
      else: {:error, :execution_forbidden}
  end

  # A provider's operation needs no own-history grant.
  defp can_recover(a, step, grants) do
    if Execution.governed?(step) and "executions.read" in a.scopes,
      do: :ok,
      else: can_read(a, grants)
  end

  defp record(%Admitted{assertion: a, journal_sequence: sequence}, step, read, request) do
    grants = grants(a)
    now = System.os_time(:millisecond)

    with :ok <- can_recover(a, step, grants),
         :ok <- check_clock(now) do
      case Projection.dispatch(a.gateway, step.dispatch_id) do
        nil when is_nil(read) -> create(a, sequence, step, request, grants, now)
        nil -> create_read(a, sequence, step, request, read, now)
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
        where: x.current_state == "recorded" and x.deadline <= ^now,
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
  defp current(%Execution{current_state: "recorded", deadline: deadline} = e, now)
       when deadline <= now do
    kind = "execution_not_submitted"
    metadata = %{"execution_id" => e.id, "step_id" => e.step_id, "deadline" => deadline}
    attrs = Map.take(e, [:gateway, :principal, :target])
    attrs = Map.merge(attrs, %{kind: kind, metadata: metadata})
    append = fn -> Journal.append_in_transaction(attrs, now) end

    case Projection.move(e, kind, metadata, append) do
      {:ok, {closed, _}} -> {:ok, closed}
      _ -> {:error, :journal_unavailable}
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

      match?({:error, _}, request) ->
        request

      true ->
        persist(a, sequence, step, request, now, binding(a, step, grants))
    end
  end

  # `read` is prepared, or says why it is refused.
  defp create_read(a, sequence, step, request, read, now) do
    cond do
      a.deadline <= now -> {:error, :assertion_expired}
      "executions.submit" not in a.scopes -> {:error, :execution_forbidden}
      not is_struct(read, Reads) -> {:error, read}
      match?({:error, _}, request) -> request
      true -> persist(a, sequence, step, request, now, read)
    end
  end

  # `work` is a read, or the approval of a core operation if it has one.
  defp persist(a, sequence, step, request, now, work) do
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

      if is_struct(work, Reads) or Capability.operation_id?(step.operation_id),
        do: {:ok, {:dispatch, receipt, work}},
        else: {:ok, receipt}
    else
      {:error, :reader_key_changed} = changed -> changed
      _ -> {:error, :journal_unavailable}
    end
  end
end
