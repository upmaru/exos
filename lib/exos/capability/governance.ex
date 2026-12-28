defmodule ExOS.Capability.Governance do
  @moduledoc """
  Applies the deployment policy (`ExOS.Policy`) to governed capabilities.

  A capability is governed if its descriptor says `governed: true`. It then resolves
  every call with `c:ExOS.Capability.plan/2`, and the policy decides on that plan. Host
  grants, scopes and approvals still apply. All other capabilities pass through
  unchanged and never read the policy.

  `propose/3`, `decide/4` and `admit/4` run inside the journal writer's transaction, so
  they see every activation that committed before. Each returns the evidence for the
  journal entry that the same transaction writes. A refusal is
  `{:error, {:policy, code, evidence}}`, where the evidence names the policy that
  refused, or only the reason if there was none.
  """

  alias ExOS.{CanonicalJSON, Capability, Journal, Policy, Repo}
  alias ExOS.Capability.{Approval, Budget}
  alias ExOS.Capability.Policy, as: HostPolicy
  alias ExOS.Journal.Entry
  alias ExOS.Policy.{Request, Store}

  @type evidence :: %{optional(String.t()) => term()}
  @type refusal :: {:error, {:policy, :unavailable | :approval_required, evidence()}}

  @spec governed?(Capability.descriptor()) :: boolean()
  def governed?(descriptor), do: Map.get(descriptor, :governed) == true

  @doc """
  Leaves out the governed operations that the active policy does not list for this
  caller. Without a usable policy that is all of them.
  """
  @spec discoverable([Capability.descriptor()], map()) :: [Capability.descriptor()]
  def discoverable(descriptors, caller) do
    if Enum.any?(descriptors, &governed?/1) do
      policy = Store.current()
      Enum.filter(descriptors, &(not governed?(&1) or listed?(policy, caller, &1)))
    else
      descriptors
    end
  end

  defp listed?({:ok, policy}, caller, descriptor),
    do: Policy.listed?(policy, caller, descriptor.operation_id)

  defp listed?(_, _, _), do: false

  @doc """
  The projects in which this caller may ask for a governed write, in ascending order:
  those that the host's entries and the active policy both have. Empty if the caller
  lacks a scope of the contract.
  """
  @spec projects(map(), Capability.descriptor()) :: [String.t()]
  def projects(caller, descriptor) do
    with [_ | _] = bound <- HostPolicy.bindings(caller, descriptor),
         {:ok, policy} <- Store.current() do
      allowed = Policy.granted_projects(policy, caller, descriptor.operation_id)

      Enum.sort(for %{"project" => name} <- bound, name in allowed, uniq: true, do: name)
    else
      _ -> []
    end
  end

  @doc "Refuses early, before any provider contact, when no policy can be used."
  @spec available(Capability.descriptor()) :: :ok | refusal()
  def available(descriptor) do
    if governed?(descriptor) do
      with {:ok, _} <- current(), do: :ok
    else
      :ok
    end
  end

  @doc """
  Whether the active policy grants this caller a governed operation on the target. Raises
  like `operator_reader?/1`, so that an agent does not take a failed read for a lost grant.
  """
  @spec named?(map()) :: boolean()
  def named?(caller) do
    case Store.current() do
      {:ok, policy} -> Policy.named?(policy, Map.take(caller, [:gateway, :principal, :target]))
      {:error, :policy_unavailable} -> raise Policy.UnavailableError
      {:error, _} -> false
    end
  end

  @doc """
  Whether the active policy lets this caller read all activity on the target, under
  the signed `journal.read` scope. Host configuration can grant the same without it.

  Raises `ExOS.Policy.UnavailableError` if the policy cannot be read. Answering `false`
  would narrow the view of an operator, who would then miss events without noticing.
  """
  @spec operator_reader?(map()) :: boolean()
  def operator_reader?(%{principal: principal, target: target, scopes: scopes}) do
    "journal.read" in scopes and
      case Store.current() do
        {:ok, policy} -> Policy.operator_reader?(policy, principal, target)
        {:error, :policy_unavailable} -> raise Policy.UnavailableError
        {:error, _} -> false
      end
  end

  def operator_reader?(_), do: false

  @doc """
  Resolves the plan of a governed call, outside the writer because the provider may be
  slow. `lease` is the caller's dispatch reservation. A core capability has no plan.
  """
  @spec prepare(map(), map(), Capability.descriptor(), module(), map(), {reference(), map()}) ::
          {:ok, Request.t() | nil} | refusal()
  def prepare(caller, context, descriptor, module, input, {lease, limits}) do
    with true <- governed?(descriptor),
         :ok <- available(descriptor),
         {:ok, plan} <- resolve(module, context, input, lease, limits.timeout_ms) do
      {:ok, request(caller, descriptor, plan)}
    else
      false -> {:ok, nil}
      :unavailable -> refuse(:unavailable, %{"policy_reason" => "plan_unavailable"})
      :refused -> refuse(:unavailable, %{"policy_reason" => "plan_refused"})
      refusal -> refusal
    end
  end

  @doc "The resolved plan as the approver reviews it."
  @spec plan(Request.t()) :: map()
  def plan(%Request{} = request), do: Map.take(request, Request.plan_fields())

  # The approver reviews the plan as canonical JSON.
  defp plan?(plan), do: Request.plan?(plan) and match?({:ok, _}, CanonicalJSON.encode(plan))

  @doc "Whether the policy would let this plan be proposed for approval."
  @spec propose(Capability.descriptor(), Request.t() | nil, integer()) ::
          {:ok, evidence()} | refusal()
  def propose(descriptor, request, now) do
    governing(descriptor, request, fn policy ->
      case Policy.evaluate(policy, request, nil, now) do
        {:deny, denial} -> deny(policy, denial)
        _ -> {:ok, Map.merge(Policy.evidence(policy), installation(policy))}
      end
    end)
  end

  @doc """
  The request behind a preview that comes back for a decision, or `nil`. A preview does
  not hold the requester's scopes, which are checked when proposing and at admission.
  """
  @spec reviewed(Capability.descriptor(), map()) :: Request.t() | nil
  def reviewed(descriptor, preview) do
    requester = Map.put(preview, :scopes, descriptor.permissions)
    if plan?(preview[:plan]), do: request(requester, descriptor, preview.plan)
  end

  @doc """
  Whether the active policy names `approver` for the plan under review. The request
  must have been made under the same policy installation. An approver can always deny,
  but can approve only what the policy still grants.
  """
  @spec decide(
          Capability.descriptor(),
          Request.t() | nil,
          map(),
          Approval.t(),
          {:approve | :deny, integer()}
        ) :: {:ok, evidence()} | refusal()
  def decide(descriptor, request, approver, approval, {decision, now}) do
    governing(descriptor, request, fn policy ->
      cond do
        given_under(approval.request_sequence) != installation(policy) or
            not Policy.approver?(policy, approver.principal, request) ->
          refuse(:approval_required, policy, "approver_not_named")

        decision == :approve ->
          propose(descriptor, request, now)

        true ->
          {:ok, Map.merge(Policy.evidence(policy), installation(policy))}
      end
    end)
  end

  @doc """
  The final check. `approval` is the recorded decision, already matched to this exact
  plan, or `nil` for a read. A policy that activates later does not change the result.
  """
  @spec admit(Capability.descriptor(), Request.t() | nil, Approval.t() | nil, integer()) ::
          {:ok, evidence()} | refusal()
  def admit(descriptor, request, approval, now) do
    governing(descriptor, request, fn policy ->
      verified = verified(approval, request)

      # An approval has to count even where the policy would not ask for one.
      stale? = verified != nil and not Policy.approved?(policy, request, verified, now)

      case Policy.evaluate(policy, request, verified, now) do
        {:deny, denial} -> deny(policy, denial)
        _ when stale? -> refuse(:approval_required, policy, "approval_not_valid")
        {:approval_required, _} -> refuse(:approval_required, policy, "approval_required")
        {:allow, _} -> {:ok, Policy.evidence(policy)}
      end
    end)
  end

  # A governed operation without its plan is refused, never treated as a core one.
  defp governing(descriptor, request, decide) do
    cond do
      not governed?(descriptor) -> {:ok, %{}}
      is_nil(request) -> refuse(:unavailable, %{"policy_reason" => "plan_unavailable"})
      true -> with {:ok, policy} <- current(), do: decide.(policy)
    end
  end

  defp current do
    with {:error, reason} <- Store.current(),
         do: refuse(:unavailable, %{"policy_reason" => Atom.to_string(reason)})
  end

  defp request(caller, descriptor, plan) do
    struct!(
      Request,
      Map.merge(plan, %{
        gateway: caller.gateway,
        principal: caller.principal,
        scopes: Map.get(caller, :scopes, []),
        required_scopes: descriptor.permissions,
        target: caller.target,
        operation: descriptor.operation_id
      })
    )
  end

  defp verified(nil, _), do: nil

  defp verified(%Approval{} = approval, request) do
    under = given_under(approval.decision_sequence)

    %Policy.Approval{
      approver: approval.approver_principal,
      principal: request.principal,
      target: request.target,
      generation: under["policy_generation"],
      operation: request.operation,
      plan_digest: request.plan_digest,
      installation: under["policy_installation"],
      expires_at: approval.expires_at
    }
  end

  defp given_under(sequence) do
    Repo.get!(Entry, sequence)
    |> Journal.metadata()
    |> Map.take(["policy_installation", "policy_generation"])
  end

  defp installation(%Policy{installation: id, generation: nil}),
    do: %{"policy_installation" => id}

  defp installation(%Policy{installation: id, generation: generation}),
    do: %{"policy_installation" => id, "policy_generation" => generation}

  defp deny(policy, denial), do: refuse(:unavailable, Policy.evidence(policy, denial))

  defp refuse(code, policy, reason),
    do: refuse(code, Map.put(Policy.evidence(policy), "policy_reason", reason))

  defp refuse(code, evidence), do: {:error, {:policy, code, evidence}}

  # The timer also stops a stalled plan whose caller disappeared.
  defp resolve(module, context, input, lease, timeout) do
    task =
      Task.Supervisor.async_nolink(ExOS.DispatchWorkers, fn ->
        {:ok, _} = :timer.kill_after(timeout)

        # Keep provider exceptions and private values out of task reports.
        try do
          with :ok <- Budget.hold(lease), do: answer(module.plan(context, input))
        catch
          _, _ -> :unavailable
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, plan}} -> {:ok, plan}
      {:ok, :refused} -> :refused
      _ -> :unavailable
    end
  rescue
    # Task.Supervisor rejects new children when the pool is full.
    RuntimeError -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  # Only a provider that answered has refused. Anything else says nothing about the plan.
  defp answer({:ok, plan}), do: if(plan?(plan), do: {:ok, plan}, else: :unavailable)
  defp answer({:error, code}) when code != :unavailable and is_atom(code), do: :refused
  defp answer(_), do: :unavailable
end
