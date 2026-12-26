defmodule ExOS.Capability.Approvals do
  @moduledoc """
  One-use decisions for trusted local adapters. The approver reviews the entire
  preview. Its digest and lifecycle metadata are persisted, and the preview itself
  only as content sealed to the reader key.

  The digest is keyed with a secret that never leaves memory. A plain digest would
  let anyone with a copy of the database confirm a guess at the input. After a
  restart no pending decision can match its plan, so request a new preview.
  """

  import Ecto.Query

  alias ExOS.{CanonicalJSON, Journal, Repo, UUIDv7}
  alias ExOS.Capability.{Approval, Audit, Budget, Governance, Policy, Registry, Schema}
  alias ExOS.Journal.{Content, Projection}

  @max_ttl_ms 300_000
  @required {:error, :approval_required}

  @doc "Creates this boot's plan digest key. Called once, before dispatch can start."
  def create_plan_key do
    :persistent_term.put({__MODULE__, :plan_key}, :crypto.strong_rand_bytes(32))
  end

  @doc """
  Binds a pending request to the resources it is about, without naming them. Like
  the plan digest it is keyed, so it confirms nothing to a reader of the database.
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
      plan = preview(context, descriptor, input, context.correlation_id, now + ttl, resolved)

      if Budget.fits?(plan, limits),
        do: save_preview(context, plan, descriptor, module, now, governed),
        else: {:rejected, :limit_exceeded}
    else
      @required
    end
  end

  defp save_preview(context, plan, descriptor, module, now, governed) do
    hash = digest(plan, descriptor, module) |> bind_expiry(plan.expires_at)
    resources = Map.take(plan.input, descriptor.resource_fields)

    metadata =
      Map.merge(metadata(plan, hash), %{
        "issued_at" => now,
        "resources_sha256" => resources_digest(plan.approval_id, resources)
      })

    # The policy check, the request and its evidence share one transaction.
    propose = &Governance.propose(descriptor, governed, &1)

    saved =
      plan
      |> CanonicalJSON.encode!()
      |> Content.with_sealed(fn content ->
        Journal.Writer.run(fn -> store_request(context, metadata, content, now, propose) end)
      end)

    case saved do
      {:ok, _} -> {:ok, plan}
      {:error, :reader_key_unavailable} -> {:rejected, :reader_key_unavailable}
      error -> error
    end
  end

  defp store_request(context, metadata, content, issued_at, propose) do
    expiry = metadata["expires_at"]

    with {:ok, now} <- reliable_time(),
         true <- issued_at <= now and now < expiry,
         {:ok, evidence} <- propose.(now),
         metadata = Map.merge(metadata, evidence),
         {:ok, entry} <- append(context, "approval_requested", metadata, content, now) do
      approval =
        Repo.insert!(%Approval{
          id: context.correlation_id,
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

  @doc "Decide the exact preview as a separately authenticated, authorized principal."
  def decide(approver, %{approval_id: id, operation_id: op, input: input} = plan, decision)
      when decision in [:approve, :deny] and byte_size(id) == 36 and byte_size(op) <= 128 do
    with {:ok, ^id} <- UUIDv7.cast(id),
         {:ok, {%{effects: :destructive} = descriptor, module}} <-
           Registry.resolve(op, plan[:target], input),
         true <- reviewable?(approver, plan, descriptor) do
      hash = digest(plan, descriptor, module) |> bind_expiry(plan.expires_at)
      resources = Map.take(input, descriptor.resource_fields)

      binding = {descriptor, module, Governance.reviewed(descriptor, plan)}
      record = &record_decision(approver, binding, resources, id, hash, decision, &1)

      plan
      |> CanonicalJSON.encode!()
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
         true <- Schema.accepts?(descriptor.input_schema, plan.input),
         true <- Policy.can_decide?(approver, descriptor, plan.input) do
      requester.target == approver.target and requester.principal != approver.principal and
        plan == preview(requester, descriptor, plan.input, plan.approval_id, expiry, plan[:plan])
    else
      _ -> false
    end
  end

  defp reviewable?(_, _, _), do: false

  defp record_decision(approver, binding, input, id, hash, decision, content) do
    {descriptor, module, governed} = binding

    with %Approval{decision: nil, plan_sha256: ^hash} = approval <-
           Projection.checked(Approval, id),
         {:ok, {^descriptor, ^module}} <-
           Registry.resolve(descriptor.operation_id, approver.target, input),
         true <- Policy.can_decide?(approver, descriptor, input),
         {:active, now} <- check_expiry(approval, approver, descriptor),
         {:ok, evidence} <-
           Governance.decide(descriptor, governed, approver, approval, {decision, now}) do
      metadata =
        Map.merge(evidence, %{
          "correlation_id" => id,
          "approval_id" => id,
          "operation_id" => descriptor.operation_id,
          "contract_version" => descriptor.contract_version,
          "decision" => Atom.to_string(decision),
          "request_sequence" => approval.request_sequence,
          "plan_sha256" => hash
        })

      with {:ok, entry} <- append(approver, "approval_decided", metadata, content, now) do
        approval
        |> Ecto.Changeset.change(
          decision: Atom.to_string(decision),
          decision_sequence: entry.sequence,
          approver_gateway: approver.gateway,
          approver_principal: approver.principal
        )
        |> Repo.update!()

        {:ok, decision}
      end
    else
      {:ok, :expired} = result -> result
      {:error, _} = error -> error
      _ -> @required
    end
  end

  @doc false
  def consume(context, descriptor, module, input, id, content, governed \\ nil)

  def consume(context, descriptor, module, input, id, content, governed)
      when byte_size(id) == 36 do
    case UUIDv7.cast(id) do
      {:ok, ^id} ->
        # The plan resolved now has to be the one that was approved.
        plan = governed && Governance.plan(governed)
        hash = preview(context, descriptor, input, id, nil, plan) |> digest(descriptor, module)
        resources = Map.take(input, descriptor.resource_fields)
        transaction(fn -> admit(context, descriptor, resources, id, hash, content, governed) end)

      _ ->
        @required
    end
  end

  def consume(_, _, _, _, _, _, _), do: @required

  defp admit(context, descriptor, resources, id, hash, content, governed) do
    with %Approval{intent_sequence: nil} = approval <- Projection.checked(Approval, id),
         true <- bind_expiry(hash, approval.expires_at) == approval.plan_sha256,
         true <- Policy.requester_granted?(context, descriptor, resources),
         {:active, now} <- check_expiry(approval, context, descriptor),
         true <-
           approval.decision == "approve" and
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
         %Approval{expiry_sequence: nil, decision: decision} = approval,
         actor,
         descriptor
       )
       when decision != "deny" do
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
    metadata = %{
      "approval_id" => approval.id,
      "correlation_id" => approval.id,
      "operation_id" => descriptor.operation_id,
      "expires_at" => approval.expires_at,
      "request_sequence" => approval.request_sequence
    }

    with {:ok, entry} <- append(actor, "approval_expired", metadata, nil, now) do
      approval |> Ecto.Changeset.change(expiry_sequence: entry.sequence) |> Repo.update!()
      {:ok, :expired}
    end
  end

  # The journal writer rolls back both the intent and projection on any error.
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

    available =
      from a in Approval,
        where:
          a.id == ^approval.id and is_nil(a.intent_sequence) and is_nil(a.expiry_sequence) and
            a.expires_at > ^now

    attrs =
      context
      |> Map.take([:gateway, :principal, :target])
      |> Map.merge(%{kind: "capability_intent", metadata: metadata, content: content})

    with true <- is_nil(context[:execution_id]) or context.live?.(),
         {:ok, entry} <- Audit.append_and_project(attrs, now),
         {1, _} <- Repo.update_all(available, set: [intent_sequence: entry.sequence]) do
      {:ok, {entry, approval}}
    else
      false -> @required
      {0, _} -> @required
      error -> error
    end
  end

  defp preview(context, descriptor, input, id, expiry, plan) do
    preview = %{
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

    if Governance.governed?(descriptor), do: Map.put(preview, :plan, plan), else: preview
  end

  defp digest(plan, descriptor, module) do
    binding = :erlang.term_to_binary({module, descriptor}, [:deterministic])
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

  defp append(identity, kind, metadata, content, now) do
    identity
    |> Map.take([:gateway, :principal, :target])
    |> Map.merge(%{kind: kind, metadata: metadata, content: content})
    |> Journal.append_in_transaction(now)
  end
end
