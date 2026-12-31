defmodule ExOS.Capability.Approvals do
  @moduledoc """
  One-use decisions. A trusted local adapter gives its approver the entire plan and
  returns it with the decision. A gateway decides a recorded write through
  `ExOS.Executions.Decision`. The digest of the plan and lifecycle metadata are persisted.

  What the approver sees is persisted only as content sealed to the reader key. For an
  operation of ExOS core that is the entire plan. A governed write shows the provider's
  preview and any comparison with a normal. Its input and plan can hold passwords.

  For a governed module, a separate digest binds the call before its provider
  resolves the plan again. Both digests use a secret that never leaves memory.
  A plain digest would let anyone with a copy of the database confirm a guess at
  the input. After a restart no pending decision can match its plan, so request
  a new preview.
  """

  alias ExOS.{CanonicalJSON, Capability, Journal, Repo, UUIDv7}
  alias ExOS.Capability.{Approval, Audit, Budget, Governance, Policy, Registry}
  alias ExOS.Executions.Unsent
  alias ExOS.Journal.{Content, Entry, Namespace, Projection}
  alias ExOS.Providers.Writes

  @max_ttl_ms 300_000
  @required {:error, :approval_required}

  @doc "Creates this boot's plan digest key. Called once, before dispatch can start."
  def create_plan_key do
    :persistent_term.put({__MODULE__, :plan_key}, :crypto.strong_rand_bytes(32))
  end

  @doc """
  Binds a pending request for an operation of ExOS core to the resources it is about, without
  naming them. Like the plan digest it is keyed, so it confirms nothing to a reader of the
  database. The request of a governed write has its namespace instead.
  """
  def resources_digest(approval_id, resources) do
    key = :persistent_term.get({__MODULE__, :plan_key})
    body = CanonicalJSON.encode!(%{"approval_id" => approval_id, "resources" => resources})

    :crypto.mac(:hmac, :sha256, key, ["exos-approval-resources/1", 0, body])
    |> Base.encode16(case: :lower)
  end

  @doc false
  def request(context, descriptor, module, input, limits, governed \\ nil) do
    now = System.os_time(:millisecond)
    ttl = Application.get_env(:exos, :approval_ttl_ms, @max_ttl_ms)

    if is_integer(ttl) and ttl in 1..@max_ttl_ms do
      resolved = governed && Governance.plan(governed)
      # A recorded execution cannot start after its deadline, so nobody is asked longer.
      expiry = min(now + ttl, Map.get(context, :deadline, now + ttl))
      plan = whole(context, descriptor, input, context.correlation_id, expiry, resolved)

      if Budget.fits?(plan, limits),
        do: save_preview(context, plan, descriptor, module, now, governed),
        else: {:rejected, :limit_exceeded}
    else
      @required
    end
  end

  defp save_preview(context, plan, descriptor, module, now, governed) do
    hash = digest(plan, descriptor, module) |> bind_expiry(plan.expires_at)
    metadata = plan |> metadata(hash) |> Map.put("issued_at", now)
    metadata = Map.merge(metadata, resources(descriptor, plan))
    namespace = Capability.Namespace.of(descriptor, plan.input)

    # The policy check, the request and its evidence share one transaction.
    propose = &Governance.propose(descriptor, governed, &1)

    metadata =
      if governed && is_atom(module) do
        proof = replan_digest(context, descriptor, module, plan.input, plan.approval_id)
        Map.put(metadata, "replan_sha256", proof)
      else
        metadata
      end

    saved =
      plan
      |> shown()
      |> Content.with_sealed(fn content ->
        attrs = context |> request(metadata, content) |> Namespace.put(namespace)
        Journal.Writer.run(fn -> store_request(attrs, now, propose) end)
      end)

    case saved do
      {:ok, _} -> {:ok, plan}
      {:error, :reader_key_unavailable} -> {:rejected, :reader_key_unavailable}
      error -> error
    end
  end

  # The policy names the approvers of a governed write by the namespace of its entry. The host
  # names those of other operations by their resources.
  defp resources(%{governed: true}, _), do: %{}

  defp resources(descriptor, %{approval_id: id, input: input}),
    do: %{"resources_sha256" => resources_digest(id, Map.take(input, descriptor.resource_fields))}

  defp store_request(%{metadata: metadata} = attrs, issued_at, propose) do
    expiry = metadata["expires_at"]

    with {:ok, now} <- reliable_time(),
         true <- issued_at <= now and now < expiry,
         {:ok, evidence} <- propose.(now),
         attrs = %{attrs | metadata: Map.merge(metadata, evidence)},
         {:ok, entry} <- Audit.append_and_project(attrs, now) do
      approval =
        Repo.insert!(%Approval{
          id: metadata["approval_id"],
          plan_sha256: metadata["plan_sha256"],
          issued_at: issued_at,
          expires_at: expiry,
          request_sequence: entry.sequence
        })

      {:ok, approval.id}
    else
      false -> @required
      error -> error
    end
  end

  # The request of a recorded write also moves its execution.
  defp request(context, metadata, content) do
    context
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: "approval_requested", content: content})
    |> Map.put(:metadata, Audit.link(metadata, context[:execution_id]))
  end

  @doc "Decide the exact plan as a separately authenticated, authorized local principal."
  def decide(approver, %{approval_id: id, operation_id: op, input: input} = plan, decision)
      when decision in [:approve, :deny] and byte_size(id) == 36 and byte_size(op) <= 128 do
    with {:ok, ^id} <- UUIDv7.cast(id),
         # Only a gateway decides on the write of a provider.
         {:ok, {%{effects: :destructive} = descriptor, module}} when is_atom(module) <-
           Registry.resolve(op, plan[:target], input),
         true <- reviewable?(approver, plan, descriptor) do
      hash = digest(plan, descriptor, module) |> bind_expiry(plan.expires_at)
      resources = Map.take(input, descriptor.resource_fields)

      binding = {descriptor, module, Governance.reviewed(descriptor, plan)}
      record = &record_decision(approver, binding, resources, id, hash, decision, &1)

      plan
      |> shown()
      |> Content.with_sealed(&transaction(fn -> record.(&1) end))
      |> case do
        {:error, {:policy, _, _}} -> @required
        result -> result
      end
    else
      _ -> @required
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def decide(_, _, _), do: @required

  defp reviewable?(approver, %{expires_at: expiry} = plan, descriptor)
       when is_integer(expiry) and expiry in 1..9_007_199_254_740_991 do
    with {:ok, requester} <- Policy.identity(plan),
         true <- Capability.accepts?(descriptor, plan.input),
         true <- Policy.can_decide?(approver, descriptor, plan.input) do
      requester.target == approver.target and requester.principal != approver.principal and
        plan == whole(requester, descriptor, plan.input, plan.approval_id, expiry, plan)
    else
      _ -> false
    end
  end

  defp reviewable?(_, _, _), do: false

  defp record_decision(approver, binding, input, id, hash, decision, content) do
    {descriptor, module, governed} = binding

    with %Approval{current_state: "pending", plan_sha256: ^hash} = approval <-
           Projection.checked(Approval, id),
         {:ok, {^descriptor, ^module}} <-
           Registry.resolve(descriptor.operation_id, approver.target, input),
         true <- Policy.can_decide?(approver, descriptor, input),
         {:active, now} <- check_expiry(approval, approver, descriptor),
         {:ok, evidence} <-
           Governance.decide(descriptor, governed, approver, approval, {decision, now}) do
      record(approver, approval, descriptor, {decision, evidence, content}, now)
    else
      {:ok, :expired} = result -> result
      {:error, _} = error -> error
      _ -> @required
    end
  end

  @doc """
  Records the first decision, and with a denial the end of the write that waits for it.
  Only inside the writer, and only after every check.
  """
  @spec record(map(), Approval.t(), Capability.descriptor(), tuple(), integer()) ::
          {:ok, :approve | :deny} | {:error, term()}
  def record(approver, approval, descriptor, {decision, evidence, content}, now) do
    metadata =
      Map.merge(evidence, %{
        "correlation_id" => approval.id,
        "approval_id" => approval.id,
        "operation_id" => descriptor.operation_id,
        "contract_version" => descriptor.contract_version,
        "decision" => Atom.to_string(decision),
        "request_sequence" => approval.request_sequence,
        "plan_sha256" => approval.plan_sha256
      })

    append = fn -> append(approver, approval, {"approval_decided", metadata, content}, now) end

    with {:ok, _} <- Projection.move(approval, "approval_decided", metadata, append),
         {:ok, _} <- end_denied(approval.id, decision, now),
         do: {:ok, decision}
  end

  @doc """
  The contract of the operation, if `plan` is exactly what this request is about and the
  operation is still the one it was made for.
  """
  @spec held(map() | nil, Approval.t()) :: {:ok, Capability.descriptor()} | :error
  def held(nil, _), do: :error

  def held(%{operation_id: op, input: input} = plan, approval) do
    with {:ok, {descriptor, module}} <- Registry.resolve(op, plan.target, input),
         hash = digest(plan, descriptor, module) |> bind_expiry(approval.expires_at),
         true <- hash == approval.plan_sha256 do
      {:ok, descriptor}
    else
      _ -> :error
    end
  end

  defp end_denied(id, :deny, now), do: Unsent.finish_waiting(id, "approval_denied", now)
  defp end_denied(_, :approve, _), do: {:ok, nil}

  @doc false
  def consume(context, descriptor, module, input, id, content, governed \\ nil)

  def consume(context, descriptor, module, input, id, content, governed)
      when byte_size(id) == 36 do
    case UUIDv7.cast(id) do
      {:ok, ^id} ->
        # The plan resolved now has to be the one that was approved.
        plan = governed && Governance.plan(governed)
        hash = whole(context, descriptor, input, id, nil, plan) |> digest(descriptor, module)
        resources = Map.take(input, descriptor.resource_fields)
        transaction(fn -> admit(context, descriptor, resources, id, hash, content, governed) end)

      _ ->
        @required
    end
  end

  def consume(_, _, _, _, _, _, _), do: @required

  # Resolving a governed module's plan can reach its provider. Check the approved
  # request first. The writer still compares the complete freshly resolved plan
  # and checks the policy in the same transaction as the intent.
  @doc false
  def before_plan(
        context,
        %{governed: true, effects: :destructive} = descriptor,
        module,
        input,
        id
      ) do
    with {:ok, ^id} <- UUIDv7.cast(id),
         %Approval{current_state: "approved"} = approval <- Projection.checked(Approval, id),
         %Entry{} = entry <- Repo.get(Entry, approval.request_sequence),
         %{"replan_sha256" => proof} <- Journal.metadata(entry),
         true <- proof == replan_digest(context, descriptor, module, input, id) do
      check_replan(approval, context, descriptor, input)
    else
      _ -> {:rejected, :approval_required}
    end
  rescue
    _ -> {:error, :journal_unavailable}
  catch
    :exit, _ -> {:error, :journal_unavailable}
  end

  def before_plan(_, _, _, _, _), do: :ok

  defp check_replan(approval, context, descriptor, input) do
    if valid_permit?(approval, context, descriptor, input),
      do: Governance.before_write(context, descriptor, input, approval),
      else: transaction(fn -> reject_late(approval.id, context, descriptor) end)
  end

  # An early refusal must still commit an observed expiry. Another caller may
  # have consumed this approval by the time we reach the writer.
  defp reject_late(id, context, descriptor) do
    with %Approval{current_state: "approved"} = approval <- Projection.checked(Approval, id),
         {:ok, :expired} = result <- check_expiry(approval, context, descriptor) do
      result
    else
      _ -> @required
    end
  end

  defp replan_digest(context, descriptor, module, input, id) do
    caller = Map.take(context, [:gateway, :principal, :target, :execution_id])
    binding = %{replan: id, caller: caller, input: input}
    digest(binding, descriptor, module) |> Base.encode16(case: :lower)
  end

  defp admit(context, descriptor, resources, id, hash, content, governed) do
    with %Approval{} = approval <- Projection.checked(Approval, id),
         true <- bind_expiry(hash, approval.expires_at) == approval.plan_sha256,
         true <- Policy.requester_granted?(context, descriptor, resources),
         {:active, now} <- check_expiry(approval, context, descriptor),
         true <-
           approval.current_state == "approved" and
             approver_current?(approval, context, descriptor, resources),
         {:ok, evidence} <- Governance.admit(descriptor, governed, approval, now) do
      claim(approval, context, descriptor, content, now, evidence)
    else
      {:ok, :expired} = result -> result
      {:error, _} = error -> error
      _ -> @required
    end
  end

  @doc false
  def valid_permit?(approval, context, descriptor, input) do
    case reliable_time() do
      {:ok, now} ->
        now >= approval.issued_at and now < approval.expires_at and
          approver_current?(approval, context, descriptor, input)

      _ ->
        false
    end
  end

  defp approver_current?(approval, context, descriptor, input) do
    approver = %{
      gateway: approval.approver_gateway,
      principal: approval.approver_principal,
      target: context.target
    }

    approver.principal != context.principal and
      Policy.approver_granted?(approver, descriptor, input)
  end

  # A rejection normally rolls back the writer transaction. Expiry must commit
  # its evidence before returning the same non-disclosing error to the caller.
  defp transaction(fun) do
    case Journal.Writer.run(fun) do
      {:ok, :expired} -> @required
      result -> result
    end
  end

  defp reliable_time do
    with {:ok, latest} <- Journal.latest_recorded_at() do
      now = System.os_time(:millisecond)
      if is_nil(latest) or latest <= now, do: {:ok, now}, else: @required
    end
  end

  defp check_expiry(
         %Approval{current_state: state} = approval,
         actor,
         descriptor
       )
       when state in ["pending", "approved"] do
    with {:ok, latest} <- Journal.latest_recorded_at() do
      now = System.os_time(:millisecond)
      high_water = latest || 0

      cond do
        max(high_water, now) >= approval.expires_at -> expire(approval, actor, descriptor, now)
        now < high_water or now < approval.issued_at -> @required
        true -> {:active, now}
      end
    end
  end

  defp check_expiry(_, _, _), do: @required

  defp expire(approval, actor, descriptor, now) do
    with {:ok, _} <- close(approval, actor, descriptor.operation_id, now),
         {:ok, _} <- Unsent.finish_waiting(approval.id, "expired", now),
         do: {:ok, :expired}
  end

  @doc "Closes a request, so that nobody can decide or use it any more. Only inside the writer."
  @spec close(Approval.t(), map(), String.t(), integer()) :: {:ok, term()} | {:error, term()}
  def close(approval, actor, operation_id, now) do
    metadata = %{
      "approval_id" => approval.id,
      "correlation_id" => approval.id,
      "operation_id" => operation_id,
      "expires_at" => approval.expires_at,
      "request_sequence" => approval.request_sequence
    }

    append = fn -> append(actor, approval, {"approval_expired", metadata, nil}, now) end
    Projection.move(approval, "approval_expired", metadata, append)
  end

  # One intent consumes the approval and starts its execution, if there is one. The journal
  # writer rolls back the intent and both transitions on any error.
  defp claim(approval, context, descriptor, content, now, evidence) do
    metadata =
      context
      |> Audit.intent_metadata(descriptor)
      |> Map.merge(evidence)
      |> Map.merge(%{
        "approval_id" => approval.id,
        "plan_sha256" => approval.plan_sha256,
        "decision_sequence" => approval.decision_sequence
      })

    attrs =
      context
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{kind: "capability_intent", metadata: metadata, content: content})
      |> Namespace.put(namespace(approval))

    append = fn -> Audit.append_and_project(attrs, now) end

    with true <- is_nil(context[:execution_id]) or context.live?.(),
         {:ok, {used, entry}} <-
           Projection.move(approval, "capability_intent", metadata, append) do
      {:ok, {entry, used}}
    else
      false -> @required
      error -> error
    end
  end

  # `resolved` holds the plan and the preview of a governed write.
  defp whole(context, descriptor, input, id, expiry, resolved) do
    plan = %{
      gateway: context.gateway,
      principal: context.principal,
      target: context.target,
      operation_id: descriptor.operation_id,
      contract_version: descriptor.contract_version,
      description: descriptor.description,
      effects: "destructive",
      input: input,
      approval_id: id,
      expires_at: expiry
    }

    if Governance.governed?(descriptor),
      do: Map.merge(plan, Map.take(resolved, [:plan, :preview, :comparison])),
      else: plan
  end

  @governed_shown [
    :gateway,
    :principal,
    :target,
    :operation_id,
    :contract_version,
    :effects,
    :approval_id,
    :expires_at,
    :preview,
    :comparison
  ]

  @doc "The bytes that are sealed for the approver. A governed plan has more than they may show."
  @spec shown(map()) :: binary()
  def shown(%{plan: _} = plan),
    do: plan |> Map.take(@governed_shown) |> CanonicalJSON.encode!()

  def shown(plan), do: CanonicalJSON.encode!(plan)

  defp digest(plan, descriptor, module) do
    source = with %Writes{} = write <- module, do: Writes.identity(write)
    binding = :erlang.term_to_binary({source, descriptor}, [:deterministic])
    body = CanonicalJSON.encode!(Map.delete(plan, :expires_at))
    key = :persistent_term.get({__MODULE__, :plan_key})
    :crypto.mac(:hmac, :sha256, key, ["exos-capability-plan/2", 0, body, 0, binding])
  end

  # The writer can bind the stored expiry without receiving the full input.
  defp bind_expiry(hash, expires_at) do
    :crypto.hash(:sha256, [hash, <<expires_at::64>>])
    |> Base.encode16(case: :lower)
  end

  defp metadata(plan, hash) do
    %{
      "approval_id" => plan.approval_id,
      "correlation_id" => plan.approval_id,
      "operation_id" => plan.operation_id,
      "contract_version" => plan.contract_version,
      "expires_at" => plan.expires_at,
      "plan_sha256" => hash
    }
  end

  defp append(identity, approval, {kind, metadata, content}, now) do
    identity
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: kind, metadata: metadata, content: content})
    |> Namespace.put(namespace(approval))
    |> Journal.append_in_transaction(now)
  end

  # What becomes of a request belongs where the request does.
  defp namespace(approval), do: Repo.get!(Entry, approval.request_sequence).namespace
end
