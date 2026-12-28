defmodule ExOS.Dispatcher do
  @moduledoc """
  Transport-independent entry point for trusted adapters. The host authenticates
  the caller and supplies its identity and scopes separately from operation input.
  Discovery never grants permission to invoke a capability.

  Every input and response is journaled as content sealed to the reader key, so
  without that key a call is refused before its intent commits.
  """

  alias ExOS.{CanonicalJSON, UUIDv7}
  alias ExOS.Capability.{Approvals, Audit, Budget, Governance, Policy, Registry, Schema}
  alias ExOS.Journal.{Content, Retention}
  alias ExOS.Package.Adapter
  alias ExOS.Providers.{Client, Reads}

  # Time to check an answer that a provider gave just before its deadline.
  @read_grace_ms 1_500

  @type caller :: %{
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          scopes: [String.t()]
        }
  @type outcome ::
          {:ok, %{correlation_id: UUIDv7.t(), result: map()}}
          | {:error,
             %{
               correlation_id: UUIDv7.t(),
               code:
                 ExOS.Capability.failure()
                 | :invalid_input
                 | :journal_unavailable
                 | :approval_required
                 | :reader_key_unavailable
                 | :storage_low
                 | :indeterminate
             }}

  @doc "Lists permitted public contracts for one exact resource binding."
  @spec discover(caller(), map()) :: [ExOS.Capability.descriptor()]
  def discover(caller, resources) do
    Registry.descriptors()
    |> Enum.filter(&(resources in Policy.bindings(caller, &1)))
    |> Governance.discoverable(caller)
    |> Enum.sort_by(& &1.operation_id)
  catch
    :exit, _ -> []
  end

  @doc "Looks up a contract if the caller has at least one complete grant."
  @spec describe(caller(), String.t()) ::
          {:ok, ExOS.Capability.descriptor()} | {:error, :unavailable}
  def describe(caller, operation_id) do
    with {:ok, descriptor, _module, _bindings} <- resolve(caller, operation_id),
         [_] <- Governance.discoverable([descriptor], caller) do
      {:ok, descriptor}
    else
      _ -> {:error, :unavailable}
    end
  end

  @doc "Request a reviewable destructive plan without invoking the capability."
  @spec dry_run(caller(), String.t(), String.t(), map()) :: outcome()
  def dry_run(caller, operation_id, version, input) do
    attempt(caller, operation_id, version, input, :preview)
  end

  @spec dispatch(caller(), String.t(), String.t(), map(), UUIDv7.t() | nil) :: outcome()
  def dispatch(caller, operation_id, version, input, approval_id \\ nil) do
    attempt(caller, operation_id, version, input, {:execute, approval_id})
  end

  @doc """
  Run an approved mutation with a lazy binary source supplied by a trusted
  adapter. Only the manifest enters the preview. The handler must verify the
  source against it and check the live permit before committing.
  """
  @spec dispatch_stream(caller(), String.t(), String.t(), map(), UUIDv7.t(), Enumerable.t()) ::
          outcome()
  def dispatch_stream(caller, operation_id, version, input, approval_id, chunks) do
    attempt(caller, operation_id, version, input, {:stream, approval_id, chunks})
  end

  @doc false
  # Only the creator of a durable receipt enters here. No caller-supplied
  # approval is accepted on this path.
  def dispatch_recorded(caller, step, execution_id, still_allowed?, approval) do
    receipt = %{id: execution_id, check: still_allowed?}

    attempt(
      caller,
      step.operation_id,
      step.contract_version,
      step.input,
      {:execute, approval},
      receipt
    )
  end

  @doc false
  # Runs a provider's read for the creator of its durable receipt. It takes a slot like any
  # other dispatch. The provider is asked once, after the intent committed, and its answer
  # is returned only after the outcome committed.
  def dispatch_read(caller, %Reads{contract: contract} = read, nonce, execution_id, deadline) do
    ids = %{correlation_id: execution_id, execution_id: execution_id}
    context = caller |> Map.take([:gateway, :principal, :target]) |> Map.merge(ids)

    reserved =
      Budget.reserve(context, fn lease, limits ->
        job = fn _ -> ask(read, deadline, limits.timeout_ms) end
        bounds = %{limits | timeout_ms: limits.timeout_ms + @read_grace_ms}

        with {:ok, intent} <- Audit.read_intent(context, read),
             do: Audit.finish_read(intent, run(lease, bounds, job, nil), nonce)
      end)

    # Without a reader key no intent commits, so the receipt has to end as refused.
    result = with {:error, :reader_key_unavailable = code} <- reserved, do: {:rejected, code}
    conclude(result, caller, contract.operation_id, execution_id, execution_id, nil)
  end

  defp ask(read, deadline, limit) do
    timeout = min(limit, deadline - System.os_time(:millisecond))

    # The provider can have gone or changed while the intent waited for the journal.
    if timeout > 0 and Reads.current?(read) do
      with {:error, failure} <- Client.read(read.binding, read.contract, read.input, timeout),
           do: {:error, read_failure(failure)}
    else
      :revoked
    end
  catch
    # An exception can quote the input or the answer.
    _, _ -> {:error, :failed}
  end

  # A provider's own words stay out, because they can hold a part of what was read.
  defp read_failure(:not_sent), do: :unavailable
  defp read_failure({:refused, %{"kind" => "binding_mismatch"}}), do: :unavailable

  defp read_failure({:refused, %{"kind" => kind}}) when kind in ["busy", "result_too_large"],
    do: :limit_exceeded

  defp read_failure({:refused, %{"kind" => "read_refused", "refusal" => refusal}}),
    do: if(match?(%{"kind" => "not_found"}, refusal), do: :not_found, else: :failed)

  defp read_failure(_), do: :failed

  @doc false
  def readable?(caller, step, approval) do
    effects = if is_nil(approval), do: :read_only, else: :destructive

    match?(
      {:ok, %{effects: ^effects}, _},
      authorize(caller, step.operation_id, step.contract_version, step.input)
    )
  end

  defp attempt(caller, operation_id, version, input, action, receipt \\ nil) do
    id = if receipt, do: receipt.id, else: UUIDv7.generate()
    request = unless receipt, do: request(operation_id, version, input)

    result =
      case authorize(caller, operation_id, version, input) do
        {:ok, descriptor, module} ->
          context =
            caller |> Map.take([:gateway, :principal, :target]) |> Map.put(:correlation_id, id)

          perform(action, caller, context, descriptor, module, input, {receipt, request})

        {:error, code} ->
          {:rejected, refusal(action, code)}
      end

    conclude(result, caller, operation_id, id, receipt[:id], request)
  end

  defp conclude(result, caller, operation_id, id, execution_id, request) do
    case result do
      {:ok, result} ->
        {:ok, %{correlation_id: id, result: result}}

      {:rejected, code} ->
        reject(caller, operation_id, id, {code, %{}}, execution_id, request)

      {:error, {:policy, code, evidence}} ->
        reject(caller, operation_id, id, {code, evidence}, execution_id, request)

      {:error, code} ->
        {:error, %{correlation_id: id, code: code}}
    end
  end

  # An approval that comes with an unauthorized call does not reveal why it failed.
  defp refusal(action, code) when action in [:preview, {:execute, nil}], do: code
  defp refusal(_, _), do: :approval_required

  defp reject(caller, operation_id, id, {code, evidence}, execution_id, request) do
    {:error, code} =
      Audit.reject(caller, operation_id, id, code, execution_id, request, evidence)

    {:error, %{correlation_id: id, code: code}}
  end

  # The sealed submission already holds a gateway's input. A local caller has no
  # other record. Input that is not canonical JSON never matches a contract.
  defp request(operation_id, version, input) do
    request = %{operation_id: operation_id, contract_version: version, input: input}

    case CanonicalJSON.encode(request) do
      {:ok, bytes} -> bytes
      {:error, :not_canonical} -> nil
    end
  end

  defp perform(:preview, caller, context, %{effects: :destructive} = descriptor, module, input, _) do
    with :ok <- Retention.ready(),
         {:ok, limits} <- Budget.limits(),
         {:ok, plan} <- propose(caller, context, descriptor, module, input) do
      Approvals.request(context, descriptor, module, input, limits, plan)
    end
  end

  defp perform(:preview, _, _, _, _, _, _), do: {:rejected, :unavailable}

  defp perform({:stream, id, chunks}, caller, context, descriptor, module, input, source) do
    if descriptor.effects == :destructive and function_exported?(module, :execute_stream, 4) do
      execute(id, caller, context, descriptor, module, input, source, {self(), chunks})
    else
      {:rejected, :unavailable}
    end
  end

  defp perform({:execute, approval_id}, caller, context, descriptor, module, input, source) do
    if descriptor.effects == :destructive and function_exported?(module, :execute_stream, 4) do
      {:rejected, :invalid_input}
    else
      execute(approval_id, caller, context, descriptor, module, input, source, nil)
    end
  end

  # Resolving a governed plan reaches the provider, so it takes a slot like a dispatch.
  defp propose(caller, context, descriptor, module, input) do
    if Governance.governed?(descriptor) do
      Budget.reserve(context, fn lease, limits ->
        Governance.prepare(caller, context, descriptor, module, input, {lease, limits})
      end)
    else
      {:ok, nil}
    end
  end

  # A write without an approval is refused before it reaches the provider.
  defp prepare(nil, _, _, %{effects: :destructive} = descriptor, _, _, _) do
    with :ok <- Governance.available(descriptor), do: {:ok, nil}
  end

  defp prepare(_, caller, context, descriptor, module, input, slot),
    do: Governance.prepare(caller, context, descriptor, module, input, slot)

  defp execute(approval_id, caller, context, descriptor, module, input, source, stream) do
    {receipt, request} = source

    job = fn permit ->
      invoke(caller, context, descriptor, module, input, permit, receipt, stream)
    end

    admission =
      if receipt,
        do: Map.merge(context, %{execution_id: receipt.id, live?: receipt.check}),
        else: context

    # Intake already checked for a receipt.
    with :ok <- if(receipt, do: :ok, else: Retention.ready()),
         do: reserve(caller, {approval_id, admission, descriptor, module, input, request}, job)
  end

  defp reserve(caller, {approval_id, admission, descriptor, module, input, request}, job) do
    Budget.reserve(admission, fn lease, limits ->
      context = Map.drop(admission, [:execution_id, :live?])

      admitted =
        with {:ok, plan} <-
               prepare(approval_id, caller, context, descriptor, module, input, {lease, limits}) do
          Content.with_sealed(
            request,
            &admit(approval_id, admission, descriptor, module, input, &1, plan)
          )
        end

      case admitted do
        {:ok, {intent, permit}} ->
          finish(intent, permit, run(lease, limits, &limit_output(job.(&1), limits), permit))

        {:error, code} when code in [:approval_required, :reader_key_unavailable] ->
          {:rejected, code}

        error ->
          error
      end
    end)
  end

  # Once a destructive intent commits, worker failure or loss of the outcome
  # write cannot establish whether the external effect occurred.
  defp finish(intent, nil, result), do: Audit.finish(intent, result, :failed)

  defp finish(intent, _permit, result) do
    outcome =
      case result do
        {:error, reason} when reason in [:failed, :limit_exceeded] -> {:error, :indeterminate}
        other -> other
      end

    case Audit.finish(intent, outcome, :indeterminate) do
      {:error, :journal_unavailable} -> {:error, :indeterminate}
      recorded -> recorded
    end
  end

  defp admit(nil, context, %{effects: :read_only} = descriptor, _, _, content, plan) do
    with {:ok, intent} <- Audit.intent(context, descriptor, content, plan),
         do: {:ok, {intent, nil}}
  end

  defp admit(id, context, %{effects: :destructive} = descriptor, module, input, content, plan) do
    Approvals.consume(context, descriptor, module, input, id, content, plan)
  end

  defp admit(_, _, _, _, _, _, _), do: {:error, :approval_required}

  defp run(lease, limits, job, permit) do
    task =
      Task.Supervisor.async_nolink(ExOS.DispatchWorkers, fn ->
        bounded(lease, limits, job, permit)
      end)

    case Task.yield(task, limits.timeout_ms) do
      {:ok, outcome} ->
        outcome

      {:exit, :killed} ->
        {:error, :limit_exceeded}

      {:exit, _reason} ->
        {:error, :failed}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :limit_exceeded}
    end
  rescue
    # Task.Supervisor rejects new children when the pool is full.
    RuntimeError -> {:error, :limit_exceeded}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # The caller may disappear before it can shut down a stalled worker.
  defp bounded(lease, limits, job, permit) do
    {:ok, timer} = :timer.kill_after(limits.timeout_ms)

    try do
      case Budget.activate(lease) do
        :ok -> job.(permit)
        _ -> :revoked
      end
    after
      :timer.cancel(timer)
    end
  end

  # Validate and measure before copying a handler result to its caller.
  defp limit_output({:ok, result} = outcome, limits) do
    if Budget.fits?(result, limits), do: outcome, else: {:error, :limit_exceeded}
  end

  defp limit_output(other, _), do: other

  # Policy and registration can change while the intent is waiting for SQLite.
  # Never run a replacement binding under an earlier binding's intent.
  defp invoke(caller, context, descriptor, module, input, permit, receipt, stream) do
    Adapter.invoke(context, descriptor, input, fn bound ->
      invoke_current(caller, bound, descriptor, module, input, permit, receipt, stream)
    end)
  catch
    # Keep adapter exceptions, exit reasons and private values out of task reports.
    _, _ -> {:error, :failed}
  end

  defp invoke_current(caller, context, descriptor, module, input, permit, receipt, stream) do
    with {:ok, ^descriptor, ^module} <-
           authorize(caller, descriptor.operation_id, descriptor.contract_version, input),
         true <- is_nil(permit) or Approvals.valid_permit?(permit, context, descriptor, input),
         :ok <- check_receipt(receipt) do
      current? = fn ->
        match?(
          {:ok, ^descriptor, ^module},
          authorize(caller, descriptor.operation_id, descriptor.contract_version, input)
        ) and
          Approvals.valid_permit?(permit, context, descriptor, input) and
          check_receipt(receipt) == :ok and connected?(stream)
      end

      result =
        case stream do
          nil when is_map_key(context, :package) and not is_nil(permit) ->
            module.execute(Map.put(context, :current?, current?), input)

          nil ->
            module.execute(handler_context(descriptor, context, caller), input)

          {_owner, chunks} ->
            module.execute_stream(context, input, chunks, current?)
        end

      validate_result(result, descriptor)
    else
      false -> {:error, :approval_required}
      _ -> :revoked
    end
  end

  # Discovery reads intersect supported operations with the authenticated scopes.
  # Keep scopes out of the intent, journal and approval context.
  defp handler_context(%{effects: :read_only}, context, caller),
    do: Map.put(context, :scopes, caller.scopes)

  defp handler_context(_, context, _), do: context

  defp connected?(nil), do: true
  defp connected?({owner, _}), do: Process.alive?(owner)

  defp check_receipt(nil), do: :ok
  defp check_receipt(receipt), do: if(receipt.check.(), do: :ok, else: :revoked)

  defp authorize(caller, operation_id, version, input) do
    case resolve(caller, operation_id) do
      {:ok, %{contract_version: ^version} = descriptor, module, bindings} ->
        cond do
          asserted_approval?(descriptor, input) -> {:error, :approval_required}
          not Schema.accepts?(descriptor.input_schema, input) -> {:error, :invalid_input}
          Map.take(input, descriptor.resource_fields) in bindings -> {:ok, descriptor, module}
          true -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  defp asserted_approval?(%{effects: :destructive}, input) when is_map(input),
    do: Enum.any?(~w(approved approval approval_id), &Map.has_key?(input, &1))

  defp asserted_approval?(_, _), do: false

  defp resolve(caller, id) when is_binary(id) and byte_size(id) <= 128 do
    Registry.resolve_for(caller, id)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp resolve(_, _), do: {:error, :unavailable}

  defp validate_result({:ok, result}, descriptor) do
    if Schema.accepts?(descriptor.result_schema, result),
      do: {:ok, result},
      else: {:error, :failed}
  end

  defp validate_result({:error, code}, descriptor) do
    if code in descriptor.failure_codes, do: {:error, code}, else: {:error, :failed}
  end

  defp validate_result(_, _), do: {:error, :failed}
end
