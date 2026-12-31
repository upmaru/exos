defmodule ExOS.Dispatcher do
  @moduledoc """
  Transport-independent entry point for trusted adapters. The host authenticates
  the caller and supplies its identity and scopes separately from operation input.
  Discovery never grants permission to invoke a capability.

  Every input and response is journaled as content sealed to the reader key, so
  without that key a call is refused before its intent commits.
  """

  alias ExOS.{CanonicalJSON, Capability, UUIDv7}
  alias ExOS.Capability.{Approvals, Audit, Budget, Governance, Policy, Registry, Schema}
  alias ExOS.Executions.{Follower, Submitted}
  alias ExOS.Journal
  alias ExOS.Journal.{Content, Retention}
  alias ExOS.Normals.Capacity
  alias ExOS.Package.Adapter
  alias ExOS.Policy.Store
  alias ExOS.Providers.{Client, Reads, Writes}

  # Time to check an answer that a provider gave just before its deadline.
  @read_grace_ms 1_500
  # The same for the answer to a submission, which the client waits for a little longer.
  @submit_grace_ms 5_000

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
    with {:ok, descriptor, _module, _bindings} <- resolve(caller, operation_id, nil),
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
    run_recorded(caller, step, %{id: execution_id, check: still_allowed?}, approval)
  end

  @doc false
  # Asks for the approval of a recorded governed write. The request gets the ID of the
  # execution, so no other decision can ever count for it. The result has the `plan` that the
  # approval binds, and `resolved`, which `dispatch_approved/4` needs back. A refusal has the
  # `reason` with which the write ends, or `nil` if the journal could not record it.
  def propose_recorded(caller, step, %{id: id, deadline: deadline}) do
    receipt = %{id: id, governed: true, deadline: deadline}
    attempt(caller, step.operation_id, step.contract_version, step.input, :preview, receipt)
  end

  @doc false
  # Runs it with the approval that `propose_recorded/3` asked for. That expires no later
  # than the receipt, and it is checked at admission and before the provider is called.
  # An external provider gets the `resolved` plan as it was approved. A capability of ExOS
  # core resolves its plan again, and it has to be the same.
  def dispatch_approved(caller, step, execution_id, resolved) do
    receipt = %{id: execution_id, check: fn -> true end, governed: true}
    more = %{step_id: step.step_id, resolved: resolved}
    run_recorded(caller, step, Map.merge(receipt, more), execution_id)
  end

  defp run_recorded(caller, step, receipt, approval) do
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

        with {:ok, intent} <- Audit.read_intent(context, read) do
          answer = lease |> run(bounds, job, nil) |> outcome(nil, false)
          Audit.finish_read(intent, answer, nonce)
        end
      end)

    # Without a reader key no intent commits, so the receipt has to end as refused.
    result = with {:error, :reader_key_unavailable = code} <- reserved, do: {:rejected, code}
    conclude(result, caller, contract.operation_id, execution_id, %{id: execution_id}, %{})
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
      authorize(caller, step.operation_id, step.contract_version, step.input, false)
    )
  end

  defp attempt(caller, operation_id, version, input, action, receipt \\ nil) do
    id = if receipt, do: receipt.id, else: UUIDv7.generate()
    request = unless receipt, do: request(operation_id, version, input)

    result =
      with {:ok, descriptor, module} <-
             authorize(caller, operation_id, version, input, held_plan?(receipt)),
           :ok <- expected(receipt, descriptor, module) do
        context =
          caller |> Map.take([:gateway, :principal, :target]) |> Map.put(:correlation_id, id)

        perform(action, caller, context, descriptor, module, input, {receipt, request})
      else
        {:error, :unavailable} ->
          unavailable(action, caller, operation_id, version, input, receipt)

        # Without a policy store all governed dispatch is disabled.
        {:error, {:policy, :unavailable, %{"policy_reason" => "policy_unconfigured"}} = reason} ->
          refusal(action, reason)

        # With no bindings at all the registry can report a stopped policy
        # before seeing the approval. Only baseline mode can check the proof
        # without a host entry. All other modes must mask the refusal.
        {:error, {:policy, :unavailable, _}}
        when is_nil(receipt) and action not in [:preview, {:execute, nil}] ->
          unavailable(action, caller, operation_id, version, input, receipt)

        {:error, reason} ->
          refusal(action, reason)
      end

    conclude(result, caller, operation_id, id, receipt, %{input: input, request: request})
  end

  # In baseline mode a closed namespace can fail the binding check itself.
  # Check the other conditions with that namespace bound for evidence only.
  # Never authorize a retry, even if the policy has reopened in the meantime.
  defp unavailable(action, caller, id, version, input, receipt) do
    with :baseline <- Store.mode(),
         {:ok, %{governed: true, effects: :destructive} = descriptor, module} <-
           authorize(caller, id, version, input, true),
         :ok <- expected(receipt, descriptor, module),
         {:error, {:policy, :unavailable, %{"policy_reason" => _} = evidence}} = denied <-
           denied_by(action, caller, descriptor, module, input, receipt),
         # An unusable policy has a reason but no layer to check.
         true <- evidence["policy_layer"] in [nil, "baseline"] do
      denied
    else
      _ -> refusal(action, :unavailable)
    end
  end

  defp denied_by(action, caller, descriptor, _, input, _)
       when action in [:preview, {:execute, nil}],
       do: Governance.before_write(caller, descriptor, input, nil)

  # Only a matching, approved local plan may reveal the policy refusal.
  defp denied_by({:execute, id}, caller, descriptor, module, input, nil) do
    context = Map.take(caller, [:gateway, :principal, :target])
    Approvals.before_plan(context, descriptor, module, input, id)
  end

  defp denied_by(_, _, _, _, _, _), do: :unavailable

  # A held provider submission goes straight to consume/7. A governed module first
  # proves its approval and checks the current policy in before_plan/5. Both checks
  # must see a project that the baseline closed after approval to record the refusal.
  defp held_plan?(%{
         governed: true,
         resolved: %{submission: nil, request: %ExOS.Policy.Request{}}
       }),
       do: true

  defp held_plan?(%{governed: true, resolved: %{submission: %{write: %Writes{}}}}), do: true
  defp held_plan?(_), do: false

  defp conclude(result, caller, operation_id, id, receipt, source) do
    case result do
      {:ok, result} -> {:ok, %{correlation_id: id, result: result}}
      {:error, code} when is_atom(code) -> failed(id, code, reason(code, %{}), receipt)
      refused -> reject(caller, operation_id, id, refused, receipt, source)
    end
  end

  # The registration can have changed since the intake looked. Only a governed write that
  # waited for its approval may run, and one that waited may not run as anything else. The
  # write of a provider always needs a recorded execution, which its receipt belongs to.
  defp expected(nil, _, module), do: if(is_atom(module), do: :ok, else: {:error, :unavailable})

  defp expected(receipt, descriptor, _) do
    write? = Governance.governed?(descriptor) and descriptor.effects == :destructive

    if write? == Map.get(receipt, :governed, false),
      do: :ok,
      else: {:error, :approval_required}
  end

  defp failed(id, code, reason, %{governed: true}),
    do: {:error, %{correlation_id: id, code: code, reason: reason}}

  defp failed(id, code, _, _), do: {:error, %{correlation_id: id, code: code}}

  # What the submitter of a governed write learns. The journal has the precise cause.
  defp reason(:journal_unavailable, _), do: nil
  defp reason(code, _) when code in [:limit_exceeded, :storage_low], do: "limit_exceeded"
  defp reason(_, %{"policy_reason" => "capacity_exceeded"}), do: "capacity_exceeded"

  defp reason(_, %{"policy_reason" => reason})
       when reason in ["plan_unavailable", "usage_unavailable"],
       do: "provider_unavailable"

  defp reason(_, %{"policy_reason" => reason}) when reason in ["plan_refused", "preview_missing"],
    do: "plan_refused"

  defp reason(_, _), do: "not_permitted"

  # The refusal ends an execution. A governed write ends as `not_submitted` instead, with
  # an entry of its own, and the refusal keeps only the correlation ID.
  defp linked(%{governed: true}), do: nil
  defp linked(receipt), do: receipt[:id]

  defp refusal(_, {:policy, _, _} = reason), do: {:error, reason}

  # An approval that comes with an unauthorized call does not reveal why it failed.
  defp refusal(action, reason) when action in [:preview, {:execute, nil}] do
    if is_atom(reason), do: {:rejected, reason}, else: {:error, reason}
  end

  defp refusal(_, _), do: {:rejected, :approval_required}

  defp reject(caller, operation_id, id, refused, receipt, source) do
    {code, evidence} =
      case refused do
        {:rejected, code} -> {code, %{}}
        {:error, {:policy, code, evidence}} -> {code, evidence}
      end

    refused = Map.merge(source, %{execution_id: linked(receipt), evidence: evidence})
    {:error, recorded} = Audit.reject(caller, operation_id, id, code, refused)

    failed(id, recorded, reason(code, evidence), receipt)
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

  defp perform(
         :preview,
         caller,
         context,
         %{effects: :destructive} = descriptor,
         module,
         input,
         {receipt, _}
       ) do
    with :ok <- Retention.ready(),
         {:ok, limits} <- Budget.limits(),
         {:ok, resolved} <- propose(caller, context, descriptor, module, input),
         recorded =
           if(receipt, do: %{execution_id: receipt.id, deadline: receipt.deadline}, else: %{}),
         context = Map.merge(context, recorded),
         {:ok, plan} <-
           Approvals.request(context, descriptor, module, input, limits, resolved) do
      {:ok,
       if(receipt,
         do: %{plan: plan, resolved: resolved && Map.delete(resolved, :sample)},
         else: plan
       )}
    end
  end

  defp perform(:preview, _, _, _, _, _, _), do: {:rejected, :unavailable}

  defp perform({:execute, id}, caller, context, descriptor, %Writes{} = write, input, source) do
    case source do
      {%{resolved: %{submission: %{}}} = receipt, _} ->
        submit(id, caller, context, {descriptor, write, input}, receipt)

      _ ->
        {:rejected, :approval_required}
    end
  end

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
  defp propose(caller, context, %{governed: true} = descriptor, module, input) do
    Budget.reserve(context, fn lease, limits ->
      with :ok <- Governance.before_write(caller, descriptor, input, nil) do
        Governance.prepare(caller, context, descriptor, module, input, {lease, limits})
      end
    end)
  end

  defp propose(_, _, _, _, _), do: {:ok, nil}

  # A write without an approval is refused before it reaches the provider.
  defp prepare(nil, _, _, %{effects: :destructive} = descriptor, _, _, _) do
    with :ok <- Governance.available(descriptor), do: {:ok, nil}
  end

  defp prepare(id, caller, admission, descriptor, module, input, slot) do
    with :ok <- Approvals.before_plan(admission, descriptor, module, input, id) do
      context = Map.drop(admission, [:execution_id, :live?])
      Governance.prepare(caller, context, descriptor, module, input, slot)
    end
  end

  # The plan that was approved goes to the provider once, after its intent committed. What
  # the provider may have got is never sent again, whatever becomes of the answer. From
  # here on the receipt says how it ends, and `ExOS.Executions.Follower` reads it.
  defp submit(id, caller, context, {descriptor, write, input}, %{resolved: resolved} = receipt) do
    held = resolved.submission
    submit_by = Writes.submit_by()

    admission =
      Map.merge(context, %{
        execution_id: receipt.id,
        live?: receipt.check,
        provider: Writes.evidence(held.write, submit_by)
      })

    Budget.reserve(admission, fn lease, limits ->
      left = min(limits.timeout_ms, submit_by - System.os_time(:millisecond))
      resolved = Capacity.sample(resolved, :admit, Capacity.deadline(left))
      consume = &Approvals.consume(admission, descriptor, write, input, id, &1, resolved)

      case Content.with_sealed(nil, consume) do
        {:ok, {intent, permit}} ->
          job = &send_plan(caller, context, {descriptor, held, input}, {receipt, intent}, &1)
          left = max(submit_by - System.os_time(:millisecond), 0) + @submit_grace_ms
          ran = run(lease, %{limits | timeout_ms: left}, job, permit)
          _ = Submitted.record(intent, sent(ran, permit), System.os_time(:millisecond))
          Follower.check()
          {:ok, :submitted}

        {:error, code} when code in [:approval_required, :reader_key_unavailable] ->
          {:rejected, code}

        error ->
          error
      end
    end)
  end

  # Provider, registration and time can change while the intent waits for the journal.
  # Authorization resolves the operation again. A replacement can have the same
  # descriptor as the provider whose plan was approved.
  defp send_plan(caller, context, {descriptor, held, input}, {receipt, intent}, permit) do
    with true <- Writes.current?(held.write) || {:void, "provider_unavailable"},
         {:ok, ^descriptor, %Writes{} = current} <-
           authorize(caller, descriptor.operation_id, descriptor.contract_version, input, true),
         true <-
           Writes.identity(current) == Writes.identity(held.write) ||
             {:void, "provider_unavailable"},
         true <- Approvals.valid_permit?(permit, context, descriptor, input) do
      %{"policy" => policy, "provider" => provider} = Journal.metadata(intent)

      Writes.submit(held, %{
        execution_id: receipt.id,
        step_id: receipt.step_id,
        policy: policy["digest"],
        submit_by: provider["submit_by"]
      })
    else
      {:void, _} = void -> void
      _ -> :revoked
    end
  catch
    # An exception can quote the plan. It does not say how far the submission came.
    _, _ -> :unknown
  end

  # Only the first two are certain. A worker that was killed may have sent the plan.
  defp sent(result, permit) when result in [:pool_full, :revoked], do: unsent(result, permit)
  defp sent({kind, _} = answer, _) when kind in [:receipt, :void], do: answer
  defp sent(_, _), do: :unknown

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
      admitted =
        with {:ok, plan} <-
               prepare(approval_id, caller, admission, descriptor, module, input, {lease, limits}) do
          Content.with_sealed(
            request,
            &admit(approval_id, admission, descriptor, module, input, &1, plan)
          )
        end

      case admitted do
        {:ok, {intent, permit}} ->
          waited? = receipt?(admission) and permit != nil and Governance.governed?(descriptor)
          ran = run(lease, limits, &limit_output(job.(&1), limits), permit)
          finish(intent, permit, outcome(ran, permit, waited?))

        {:error, code} when code in [:approval_required, :reader_key_unavailable] ->
          {:rejected, code}

        error ->
          error
      end
    end)
  end

  defp receipt?(admission), do: is_map_key(admission, :execution_id)

  defp outcome(result, permit, true), do: unsent(result, permit)
  defp outcome(:pool_full, _, false), do: {:error, :limit_exceeded}
  defp outcome(result, _, false), do: result

  # These results come only from checks before the call to the provider.
  defp unsent(:pool_full, _), do: {:void, "limit_exceeded"}

  defp unsent(result, %{expires_at: expiry})
       when result in [:revoked, {:error, :approval_required}] do
    late? = expiry <= System.os_time(:millisecond)
    {:void, if(late?, do: "expired", else: "not_permitted")}
  end

  defp unsent(result, _), do: result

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

  defp admit(nil, context, %{effects: :read_only} = descriptor, _, input, content, plan) do
    with {:ok, intent} <- Audit.intent(context, descriptor, input, content, plan),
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
    RuntimeError -> :pool_full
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
    %{operation_id: id, contract_version: version} = descriptor
    authorized = fn -> authorize(caller, id, version, input, permit != nil) end

    with {:ok, ^descriptor, ^module} <- authorized.(),
         true <- is_nil(permit) or Approvals.valid_permit?(permit, context, descriptor, input),
         :ok <- check_receipt(receipt) do
      current? = fn ->
        match?({:ok, ^descriptor, ^module}, authorized.()) and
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

  # Only a held plan or a committed intent can proceed with bound resources.
  # A failed attempt can also check them solely to explain a denial in the journal.
  defp authorize(caller, operation_id, version, input, bound?) do
    case resolve(caller, operation_id, if(bound? and is_map(input), do: input)) do
      {:ok, %{contract_version: ^version} = descriptor, module, bindings} ->
        cond do
          asserted_approval?(descriptor, input) -> {:error, :approval_required}
          not Capability.accepts?(descriptor, module, input) -> {:error, :invalid_input}
          Map.take(input, descriptor.resource_fields) in bindings -> {:ok, descriptor, module}
          true -> {:error, :unavailable}
        end

      other ->
        unresolved(other)
    end
  end

  defp unresolved({:error, _} = error), do: error
  defp unresolved(_), do: {:error, :unavailable}

  defp asserted_approval?(%{effects: :destructive}, input) when is_map(input),
    do: Enum.any?(~w(approved approval approval_id), &Map.has_key?(input, &1))

  defp asserted_approval?(_, _), do: false

  defp resolve(caller, id, bound) when is_binary(id) and byte_size(id) <= 128 do
    Registry.resolve_for(caller, id, bound)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp resolve(_, _, _), do: {:error, :unavailable}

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
