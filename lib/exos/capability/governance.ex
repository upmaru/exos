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
  alias ExOS.Normals
  alias ExOS.Normals.{Capacity, Comparison}
  alias ExOS.Policy.{Request, Store}
  alias ExOS.Providers.{Usage, Writes}

  # Nobody knows what the policy grants, but it is kept and can be read again later.
  @unreadable [:policy_unavailable, :policy_host_unknown]

  @type evidence :: %{optional(String.t()) => term()}
  @typedoc """
  What a provider resolved a call to. Only a write has a preview. `submission` is what is
  sent to an external provider after the approval.
  """
  @type resolved :: %{
          required(:request) => Request.t(),
          required(:preview) => map() | nil,
          optional(:comparison) => map(),
          optional(:sample) => {:preview | :admit, non_neg_integer(), Usage.t()},
          optional(:submission) => Writes.plan() | nil
        }
  @typedoc "What the active policy lets a caller decide: namespaces by operation."
  @type approver :: %{
          caller: map(),
          namespaces: %{String.t() => [String.t(), ...]},
          policy: map(),
          installation: map()
        }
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
  The namespaces in which this caller may ask for a governed write, in ascending order:
  those that the active policy grants, and in a mode with entries of the host only those
  that they have too. Empty if the caller lacks a scope of the contract.
  """
  @spec namespaces(map(), Capability.descriptor()) :: [String.t()]
  def namespaces(caller, %{namespace_field: field} = descriptor) do
    with [_ | _] = bound <- HostPolicy.bindings(caller, descriptor),
         {:ok, policy} <- Store.current() do
      allowed = Policy.granted_namespaces(policy, caller, descriptor.operation_id)

      Enum.sort(for %{^field => name} <- bound, name in allowed, uniq: true, do: name)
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
  A write can wait for a slot after intake. Before sending the input to a planner,
  check the caller and any previous approval against one current policy. The writer
  still checks the complete plan at admission.
  """
  @spec before_write(map(), Capability.descriptor(), map(), Approval.t() | nil) :: :ok | refusal()
  def before_write(caller, descriptor, input, approval) do
    namespace = input[descriptor.namespace_field]
    operation = descriptor.operation_id

    with {:ok, policy} <- current() do
      case Policy.check_namespace(policy, caller, operation, namespace) do
        :ok -> check_approver(policy, approval, caller.target, operation, namespace)
        {:deny, denial} -> deny(policy, denial)
      end
    end
  end

  defp check_approver(_, nil, _, _, _), do: :ok

  defp check_approver(policy, approval, target, operation, namespace) do
    namespaces = Policy.approver_namespaces(policy, approval.approver_principal, target)

    if given_under(approval.decision_sequence) == installation(policy) and
         namespace in Map.get(namespaces, operation, []) do
      :ok
    else
      refuse(:approval_required, policy, "approval_not_valid")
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
      {:error, reason} when reason in @unreadable -> raise Policy.UnavailableError
      {:error, _} -> false
    end
  end

  @doc """
  Whether the active policy lets this caller read all activity on the target, under
  the signed `journal.read` scope. Host configuration can grant the same without it.

  Raises `ExOS.Policy.UnavailableError` if the policy cannot be read, or if a damaged seed
  hides the host that it is for. Both can pass, and the policy is kept. Answering `false`
  would narrow the view of an operator, who would then miss events without noticing.
  """
  @spec operator_reader?(map()) :: boolean()
  def operator_reader?(%{principal: principal, target: target, scopes: scopes}) do
    "journal.read" in scopes and
      case Store.current() do
        {:ok, policy} -> Policy.operator_reader?(policy, principal, target)
        {:error, reason} when reason in @unreadable -> raise Policy.UnavailableError
        {:error, _} -> false
      end
  end

  def operator_reader?(_), do: false

  @doc """
  What the active policy lets this caller decide under the signed scope
  `approvals.decide`, or `nil` for nothing.

  Raises like `operator_reader?/1`, so that an approver misses no request either.
  """
  @spec approver(map()) :: approver() | nil
  def approver(%{principal: principal, target: target, scopes: scopes} = a) do
    with true <- "approvals.decide" in scopes,
         {:ok, policy} <- Store.current(),
         namespaces when namespaces != %{} <-
           Policy.approver_namespaces(policy, principal, target) do
      %{
        caller: Map.take(a, [:gateway, :principal, :target]),
        namespaces: namespaces,
        policy: Policy.identity(policy),
        installation: installation(policy)
      }
    else
      {:error, reason} when reason in @unreadable -> raise Policy.UnavailableError
      _ -> nil
    end
  end

  @doc """
  Whether this approver may decide the recorded write that an `approval_requested` entry
  is about. The target and the namespace of the entry say where the write belongs, so this
  needs nothing that a restart loses.
  """
  @spec decides?(approver() | nil, Entry.t()) :: boolean()
  def decides?(nil, _), do: false

  def decides?(%{caller: a, namespaces: namespaces} = approver, %Entry{} = entry) do
    m = Journal.metadata(entry)

    entry.gateway == a.gateway and entry.target == a.target and entry.principal != a.principal and
      is_map_key(m, "execution_id") and under(m) == approver.installation and
      entry.namespace in Map.get(namespaces, m["operation_id"], [])
  end

  @doc """
  Resolves the plan of a governed call, outside the writer because the provider may be
  slow. `lease` is the caller's dispatch reservation. A core capability has no plan.

  On the live path ask for usage with the resolved plan. Only trusted code may
  supply a usage sample for a comparison. Check it after planning, because
  the report can expire or the provider can restart while resolving the plan.
  Neither the input nor the provider's preview can supply the comparison.
  """
  @spec prepare(
          map(),
          map(),
          Capability.descriptor(),
          module() | Writes.t(),
          map(),
          {reference(), map()}
        ) :: {:ok, resolved() | nil} | refusal()
  @spec prepare(
          map(),
          map(),
          Capability.descriptor(),
          module() | Writes.t(),
          map(),
          {reference(), map()},
          Usage.t() | nil | :live
        ) :: {:ok, resolved() | nil} | refusal()
  def prepare(caller, context, descriptor, module, input, {lease, limits}, usage \\ :live) do
    with true <- governed?(descriptor),
         :ok <- available(descriptor),
         deadline = Capacity.deadline(limits.timeout_ms),
         {:ok, plan, preview, submission} <-
           resolve(module, context, input, lease, limits.timeout_ms),
         :ok <- complete(descriptor, input, plan, preview) do
      request = request(caller, descriptor, plan)
      resolved = %{request: request, preview: preview, submission: submission}
      {:ok, preview(resolved, usage, deadline)}
    else
      false -> {:ok, nil}
      :no_preview -> refuse(:unavailable, %{"policy_reason" => "preview_missing"})
      :unavailable -> refuse(:unavailable, %{"policy_reason" => "plan_unavailable"})
      :refused -> refuse(:unavailable, %{"policy_reason" => "plan_refused"})
      refusal -> refusal
    end
  end

  # The namespace that the contract declares decides, so the plan cannot name another one.
  defp complete(%{namespace_field: field} = descriptor, input, plan, preview) do
    cond do
      plan.namespace != (field && input[field]) -> :unavailable
      descriptor.effects == :destructive and is_nil(preview) -> :no_preview
      true -> :ok
    end
  end

  defp preview(resolved, :live, deadline) do
    case Capacity.sample(resolved, :preview, deadline) do
      %{sample: {:preview, _, usage}} = sampled -> compare(sampled, usage)
      other -> other
    end
  end

  defp preview(resolved, usage, _), do: compare(resolved, usage)

  defp compare(
         %{submission: %{write: write, guard: guard}, request: request} = resolved,
         %Usage{} = usage
       ) do
    target = request.target
    operation = request.operation

    with %Writes{
           binding: %{target: ^target, guard: ^guard},
           contract: %{operation_id: ^operation, effects: :planned}
         } <- write,
         {:ok, policy} <- Store.current(),
         {room, names} <- Capacity.scope(policy, resolved),
         active = Normals.active(Comparison.key(request)),
         normal = active && Normals.document(active),
         {:ok, report} <- Usage.for_write(usage, write, names),
         {:ok, result} <- Comparison.compare(request, resolved.preview, normal, report, room) do
      Map.put(resolved, :comparison, result)
    else
      _ -> resolved
    end
  end

  defp compare(resolved, _), do: resolved

  @doc "The resolved plan and its preview, which an approval binds."
  @spec plan(resolved()) :: %{
          required(:plan) => map(),
          required(:preview) => map() | nil,
          optional(:comparison) => map()
        }
  def plan(%{request: request} = resolved) do
    resolved
    |> Map.take([:preview, :comparison])
    |> Map.put(:plan, Map.take(request, Request.plan_fields()))
  end

  # The digest of an approval covers both as canonical JSON.
  defp plan?(plan), do: Request.plan?(plan) and canonical?(plan)
  defp preview?(preview), do: is_map(preview) and not is_struct(preview) and canonical?(preview)
  defp canonical?(value), do: match?({:ok, _}, CanonicalJSON.encode(value))

  @doc """
  Whether the policy would let this plan be proposed for approval, and somebody can decide
  it who sees every restricted setting.
  """
  @spec propose(Capability.descriptor(), resolved() | nil, integer()) ::
          {:ok, evidence()} | refusal()
  def propose(descriptor, resolved, now) do
    governing(descriptor, resolved, fn policy, request ->
      case Policy.evaluate(policy, request, nil, now) do
        {:deny, denial} -> deny(policy, denial)
        _ -> askable(policy, request, resolved)
      end
    end)
  end

  defp askable(policy, request, %{preview: preview} = resolved) do
    cond do
      hides_restricted?(request, preview) ->
        refuse(:unavailable, policy, "restricted_setting_hidden")

      not Policy.approvable?(policy, request) ->
        refuse(:unavailable, policy, "no_approver")

      true ->
        capacity(
          policy,
          resolved,
          :preview,
          Map.merge(Policy.evidence(policy), installation(policy))
        )
    end
  end

  # The plan says what is restricted. A device has no name there, so the preview has to
  # mark as many as the plan has.
  defp hides_restricted?(request, %{
         "config" => %{} = config,
         "devices" => %{} = devices,
         "restricted" => %{"devices" => names},
         "omitted" => %{"devices" => %{} = omitted}
       })
       when is_list(names) do
    keys = for {:config_key, key} <- Request.restricted(request), do: key
    count = Enum.count(request.devices, &Request.restricted?/1)

    not Enum.all?(keys, &is_map_key(config, &1)) or
      length(Enum.uniq(names)) != count or
      not Enum.all?(names, &(is_map_key(devices, &1) and omitted[&1] in [nil, []]))
  end

  defp hides_restricted?(_, _), do: true

  @doc """
  The request behind a plan that comes back for a decision, or `nil`. The plan does
  not hold the requester's scopes, which are checked when proposing and at admission.
  """
  @spec reviewed(Capability.descriptor(), map()) :: resolved() | nil
  def reviewed(descriptor, whole) do
    requester = Map.put(whole, :scopes, descriptor.permissions)

    if plan?(whole[:plan]) and preview?(whole[:preview]) do
      whole
      |> Map.take([:preview, :comparison])
      |> Map.put(:request, request(requester, descriptor, whole.plan))
    end
  end

  @doc """
  Whether the active policy names `approver` for the plan under review. The request
  must have been made under the same policy installation. An approver can always deny,
  but can approve only what the policy still grants.
  """
  @spec decide(
          Capability.descriptor(),
          resolved() | nil,
          map(),
          Approval.t(),
          {:approve | :deny, integer()}
        ) :: {:ok, evidence()} | refusal()
  def decide(descriptor, resolved, approver, approval, {decision, now}) do
    governing(descriptor, resolved, fn policy, request ->
      cond do
        given_under(approval.request_sequence) != installation(policy) or
          approver.gateway != request.gateway or
            not Policy.approver?(policy, approver.principal, request) ->
          refuse(:approval_required, policy, "approver_not_named")

        decision == :approve ->
          propose(descriptor, resolved, now)

        true ->
          {:ok, Map.merge(Policy.evidence(policy), installation(policy))}
      end
    end)
  end

  @doc """
  The final check. `approval` is the recorded decision, already matched to this exact
  plan, or `nil` for a read. A policy that activates later does not change the result.
  """
  @spec admit(Capability.descriptor(), resolved() | nil, Approval.t() | nil, integer()) ::
          {:ok, evidence()} | refusal()
  def admit(descriptor, resolved, approval, now) do
    governing(descriptor, resolved, fn policy, request ->
      verified = verified(approval, request)

      # An approval has to count even where the policy would not ask for one.
      stale? = verified != nil and not Policy.approved?(policy, request, verified, now)

      case Policy.evaluate(policy, request, verified, now) do
        {:deny, denial} -> deny(policy, denial)
        _ when stale? -> refuse(:approval_required, policy, "approval_not_valid")
        {:approval_required, _} -> refuse(:approval_required, policy, "approval_required")
        {:allow, _} -> capacity(policy, resolved, :admit, Policy.evidence(policy))
      end
    end)
  end

  defp capacity(policy, resolved, stage, evidence) do
    case Capacity.check(policy, resolved, stage) do
      {:ok, extra} -> {:ok, Map.merge(evidence, extra)}
      {:error, refusal} -> refuse(:unavailable, Map.merge(Policy.evidence(policy), refusal))
    end
  end

  # A governed operation without its plan is refused, never treated as a core one.
  defp governing(descriptor, resolved, decide) do
    cond do
      not governed?(descriptor) -> {:ok, %{}}
      is_nil(resolved) -> refuse(:unavailable, %{"policy_reason" => "plan_unavailable"})
      true -> with {:ok, policy} <- current(), do: decide.(policy, resolved.request)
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

  defp given_under(sequence), do: Entry |> Repo.get!(sequence) |> Journal.metadata() |> under()
  defp under(metadata), do: Map.take(metadata, ["policy_installation", "policy_generation"])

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
          with :ok <- Budget.hold(lease), do: answer(ask(module, context, input, timeout))
        catch
          _, _ -> :unavailable
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, _, _, _} = resolved} -> resolved
      {:ok, :refused} -> :refused
      _ -> :unavailable
    end
  rescue
    # Task.Supervisor rejects new children when the pool is full.
    RuntimeError -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp ask(%Writes{} = write, _, input, timeout), do: Writes.plan(write, input, timeout)
  defp ask(module, context, input, _), do: module.plan(context, input)

  # Only a provider that answered has refused. Anything else says nothing about the plan.
  defp answer({:ok, plan}), do: answer({:ok, plan, nil, nil})
  defp answer({:ok, plan, nil}) when is_map(plan), do: :unavailable
  defp answer({:ok, plan, preview}), do: answer({:ok, plan, preview, nil})

  defp answer({:ok, plan, preview, submission}) do
    if plan?(plan) and (is_nil(preview) or preview?(preview)),
      do: {:ok, plan, preview, submission},
      else: :unavailable
  end

  defp answer(:refused), do: :refused

  defp answer({:error, code}) when code != :unavailable and is_atom(code), do: :refused
  defp answer(_), do: :unavailable
end
