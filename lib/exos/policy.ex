defmodule ExOS.Policy do
  @moduledoc """
  Deployment policy: which governed operations a caller may run on this host.

  The deployment selects one mode, and the mode decides which documents apply.

  | Mode | Documents | Effective authority |
  | --- | --- | --- |
  | `:baseline` | `baseline` and `owner_grants` | caller scopes ∩ baseline ∩ owner grants |
  | `:enrolled` | `central` | caller scopes ∩ central policy |
  | `:standalone` | `standalone` | caller scopes ∩ local policy |

  Evaluation is pure and denies by default. In every document one single grant has
  to cover the whole request. See `docs/deployment-policy.md` for the format.

  This is separate from `ExOS.Capability.Policy`, which holds the host grants of
  core capabilities. In the mode `:baseline` it takes the namespaces of governed writes from
  the baseline. `ExOS.Capability.Governance` applies this one to governed ones.
  """

  alias ExOS.CanonicalJSON
  alias ExOS.Policy.{Approval, Document, Grant, Request}

  @kinds %{
    baseline: [:baseline, :owner_grants],
    enrolled: [:central],
    standalone: [:standalone]
  }

  @enforce_keys [:mode, :installation, :target, :layers]
  defstruct [:mode, :installation, :target, :generation, :layers]

  @type mode :: :baseline | :enrolled | :standalone

  @typedoc """
  The documents in force. `installation` identifies this selection of a mode and
  changes with every mode change, which ends the approvals given before it.
  """
  @type t :: %__MODULE__{
          mode: mode(),
          installation: String.t(),
          target: String.t(),
          generation: pos_integer() | nil,
          layers: [Document.t()]
        }

  @type denial :: %{
          required(:reason) =>
            :policy_not_valid | :scope_missing | :operation_not_granted | :not_granted,
          optional(:layer) => Document.kind(),
          optional(:violations) => [Grant.violation()]
        }

  @type decision ::
          {:allow, %{grants: [String.t()], approver: String.t() | nil}}
          | {:approval_required,
             %{grants: [String.t()], settings: [{:config_key | :device_type, String.t()}]}}
          | {:deny, denial()}

  @doc "The document kinds that `mode` uses, all of which it needs."
  @spec kinds(mode()) :: [Document.kind()]
  def kinds(mode), do: Map.fetch!(@kinds, mode)

  @doc """
  Combines the documents of one mode. A document of another mode, a missing or
  repeated one, or documents for different targets make no policy.
  """
  @spec compose(mode(), String.t(), [Document.t()]) :: {:ok, t()} | {:error, :policy_incomplete}
  def compose(mode, installation, documents) when is_map_key(@kinds, mode) do
    documents = Enum.sort_by(documents, & &1.kind)

    with true <- Enum.map(documents, & &1.kind) == kinds(mode),
         [target] <- documents |> Enum.map(& &1.target) |> Enum.uniq() do
      {:ok,
       %__MODULE__{
         mode: mode,
         installation: installation,
         target: target,
         generation: hd(documents).generation,
         layers: documents
       }}
    else
      _ -> {:error, :policy_incomplete}
    end
  end

  @doc """
  Names the policy that governs a decision. In baseline mode the digest covers both
  documents, so it changes when either does.
  """
  @spec identity(t()) :: map()
  def identity(%__MODULE__{mode: :baseline, layers: [baseline, owner_grants]}) do
    content = CanonicalJSON.encode!([baseline.digest, owner_grants.digest])
    digest = :crypto.hash(:sha256, ["exos-effective-policy/1", 0, content])

    %{
      baseline_revision: baseline.revision,
      owner_grants_revision: owner_grants.revision,
      digest: "sha256:" <> Base.encode16(digest, case: :lower)
    }
  end

  def identity(%__MODULE__{layers: [document]}),
    do: Map.take(document, [:issuer, :revision, :digest])

  @doc "The identity as journal metadata."
  @spec evidence(t()) :: %{String.t() => map()}
  def evidence(policy) do
    %{"policy" => Map.new(identity(policy), fn {key, value} -> {Atom.to_string(key), value} end)}
  end

  @doc "The evidence of a refusal. What was missing may name resources, so it is left out."
  @spec evidence(t(), denial()) :: %{String.t() => term()}
  def evidence(policy, denial) do
    evidence = Map.put(evidence(policy), "policy_reason", Atom.to_string(denial.reason))

    case denial do
      %{layer: layer} -> Map.put(evidence, "policy_layer", Atom.to_string(layer))
      _ -> evidence
    end
  end

  @doc """
  Decides one request at `now` (Unix ms). `approval` is a verified, unspent approval
  or `nil`. One that does not fit this exact request counts as none.
  """
  @spec evaluate(t(), Request.t(), Approval.t() | nil, integer()) :: decision()
  def evaluate(%__MODULE__{} = policy, %Request{} = request, approval, now) do
    with :ok <- valid(policy, now),
         :ok <- scopes(request),
         {:ok, grants} <- permits(policy.layers, request) do
      ids = grants |> Enum.map(& &1.id) |> Enum.uniq()
      settings = Request.restricted(request)

      cond do
        settings == [] and Grant.approval(grants) == :restricted ->
          {:allow, %{grants: ids, approver: nil}}

        approved?(policy, request, approval, now) ->
          {:allow, %{grants: ids, approver: approval.approver}}

        true ->
          {:approval_required, %{grants: ids, settings: settings}}
      end
    end
  end

  @doc """
  The namespaces in which `evaluate/4` would allow this request without an approval, in
  ascending byte order. The request's own namespace does not matter.
  """
  @spec namespaces(t(), Request.t(), integer()) :: [String.t()]
  def namespaces(%__MODULE__{} = policy, %Request{} = request, now) do
    request = %{request | namespace: nil}

    with :ok <- valid(policy, now),
         :ok <- scopes(request),
         [] <- Request.restricted(request) do
      covering = Enum.map(policy.layers, &covering(&1, request))

      # One grant that asks for an approval counts, whatever the others say. Only
      # `:restricted` does not ask, as in `evaluate/4`.
      {free, asking} = covering |> Enum.concat() |> Enum.split_with(&(&1.approval == :restricted))
      asked = named(asking)

      common(covering)
      |> MapSet.intersection(named(free))
      |> MapSet.difference(asked)
      |> Enum.sort()
    else
      _ -> []
    end
  end

  defp covering(layer, request) do
    Enum.filter(
      layer.grants,
      &(Grant.applies?(&1, request) and Grant.violations(&1, request) == [])
    )
  end

  # The namespaces that every document names in one of these grants.
  defp common(grants), do: grants |> Enum.map(&named/1) |> Enum.reduce(&MapSet.intersection/2)
  defp named(grants), do: MapSet.new(Enum.flat_map(grants, & &1.namespaces))

  @doc """
  Whether every document names `principal` as an approver for this request. Nobody
  approves their own request.
  """
  @spec approver?(t(), String.t(), Request.t()) :: boolean()
  def approver?(%__MODULE__{layers: layers}, principal, %Request{} = request) do
    principal != request.principal and
      Enum.all?(layers, fn layer ->
        Enum.any?(layer.approvers, fn entry ->
          principal in entry.principals and request.target in entry.targets and
            request.operation in entry.operations and
            (is_nil(request.namespace) or request.namespace in entry.namespaces)
        end)
      end)
  end

  @doc "Whether anybody can approve this request: every document names one other principal."
  @spec approvable?(t(), Request.t()) :: boolean()
  def approvable?(%__MODULE__{layers: [first | _]} = policy, %Request{} = request) do
    first.approvers
    |> Enum.flat_map(& &1.principals)
    |> Enum.any?(&approver?(policy, &1, request))
  end

  @doc """
  The namespaces for which every document names `principal` as an approver on `target`, by
  operation. An operation without such a namespace is left out.
  """
  @spec approver_namespaces(t(), String.t(), String.t()) :: %{String.t() => [String.t(), ...]}
  def approver_namespaces(%__MODULE__{layers: layers}, principal, target) do
    layers
    |> Enum.map(fn layer ->
      for entry <- layer.approvers,
          principal in entry.principals and target in entry.targets,
          operation <- entry.operations,
          namespace <- entry.namespaces,
          into: MapSet.new(),
          do: {operation, namespace}
    end)
    |> Enum.reduce(&MapSet.intersection/2)
    |> Enum.sort()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Whether every document has a grant for this caller, target and operation. That is
  enough to show the operation, not to run it.
  """
  @spec listed?(t(), map(), String.t()) :: boolean()
  def listed?(%__MODULE__{layers: layers}, caller, operation) do
    Enum.all?(layers, fn layer ->
      Enum.any?(layer.grants, &Grant.names?(&1, caller, operation))
    end)
  end

  @doc "Whether every document has a grant for this caller and target for one same operation."
  @spec named?(t(), map()) :: boolean()
  def named?(%__MODULE__{layers: [first | _]} = policy, caller) do
    first.grants
    |> Enum.flat_map(& &1.operations)
    |> Enum.uniq()
    |> Enum.any?(&listed?(policy, caller, &1))
  end

  @doc """
  The namespaces that every document grants this caller for an operation, in ascending byte
  order. That is enough to submit it there. `evaluate/4` then decides on the plan, and a
  grant can ask for an approval, unlike in `namespaces/3`.
  """
  @spec granted_namespaces(t(), map(), String.t()) :: [String.t()]
  def granted_namespaces(%__MODULE__{layers: layers}, caller, operation) do
    layers
    |> Enum.map(fn layer -> Enum.filter(layer.grants, &Grant.names?(&1, caller, operation)) end)
    |> common()
    |> Enum.sort()
  end

  @doc "The first document that no longer lets this caller ask for a plan, if any."
  @spec check_namespace(t(), map(), String.t(), String.t()) :: :ok | {:deny, denial()}
  def check_namespace(%__MODULE__{layers: layers}, caller, operation, namespace) do
    Enum.reduce_while(layers, :ok, fn layer, :ok ->
      grants = Enum.filter(layer.grants, &Grant.names?(&1, caller, operation))

      cond do
        grants == [] -> {:halt, {:deny, %{reason: :operation_not_granted, layer: layer.kind}}}
        namespace in named(grants) -> {:cont, :ok}
        true -> {:halt, {:deny, %{reason: :not_granted, layer: layer.kind}}}
      end
    end)
  end

  @doc """
  Whether the policy opens a namespace of `target` to anybody: every document grants one same
  principal one same operation there. A grant that asks for an approval counts too.
  """
  @spec open?(t(), String.t(), String.t(), integer()) :: boolean()
  def open?(%__MODULE__{} = policy, target, namespace, now) do
    valid(policy, now) == :ok and
      policy.layers |> Enum.map(&opening(&1, target, namespace)) |> shared?(nil, [])
  end

  # The grants of one document there, with sets, because each list can have 256 names.
  defp opening(layer, target, namespace) do
    for grant <- layer.grants, target in grant.targets, namespace in grant.namespaces do
      {grant, MapSet.new(grant.operations), MapSet.new(grant.principals)}
    end
  end

  # Takes one grant of each document. Together they open it if they have an operation and a
  # principal in common. Two grants of the same document never combine.
  defp shared?([], _, chosen) do
    Enum.any?(chosen, fn {_, _, principals} ->
      Enum.any?(principals, fn principal -> Enum.all?(chosen, &opens?(&1, principal)) end)
    end)
  end

  defp shared?([grants | rest], operations, chosen) do
    Enum.any?(grants, fn {_, own, _} = grant ->
      common = if operations, do: MapSet.intersection(operations, own), else: own
      MapSet.size(common) > 0 and shared?(rest, common, [grant | chosen])
    end)
  end

  defp opens?({grant, _, principals}, principal),
    do: principal in principals or Grant.new_principal?(grant, principal)

  @doc """
  The namespaces that one document opens for an operation on `target`, whoever its grants
  name, in ascending byte order.
  """
  @spec open_namespaces(Document.t(), String.t(), String.t()) :: [String.t()]
  def open_namespaces(%Document{grants: grants}, target, operation) do
    grants
    |> Enum.filter(&(target in &1.targets and operation in &1.operations))
    |> named()
    |> Enum.sort()
  end

  @doc "Whether every document lets `principal` read all callers' activity on `target`."
  @spec operator_reader?(t(), String.t(), String.t()) :: boolean()
  def operator_reader?(%__MODULE__{layers: layers}, principal, target) do
    Enum.all?(layers, fn layer ->
      Enum.any?(layer.operator_readers, &(principal in &1.principals and target in &1.targets))
    end)
  end

  defp valid(policy, now) do
    case Enum.find(policy.layers, &(not Document.valid_at?(&1, now))) do
      nil -> :ok
      layer -> {:deny, %{reason: :policy_not_valid, layer: layer.kind}}
    end
  end

  # An operation that declares no scope is a registration error, not an open one.
  defp scopes(%Request{required_scopes: [_ | _] = required, scopes: scopes}) do
    if required -- scopes == [], do: :ok, else: {:deny, %{reason: :scope_missing}}
  end

  defp scopes(_), do: {:deny, %{reason: :scope_missing}}

  defp permits(layers, request) do
    Enum.reduce_while(layers, {:ok, []}, fn layer, {:ok, permitted} ->
      case permit(layer, request) do
        {:ok, grants} -> {:cont, {:ok, permitted ++ grants}}
        denial -> {:halt, denial}
      end
    end)
  end

  # Returns every covering grant, so one that asks for approval is not bypassed by
  # another that does not. A denial reports the grant that came closest.
  defp permit(layer, request) do
    checked =
      for grant <- layer.grants,
          Grant.applies?(grant, request),
          do: {grant, Grant.violations(grant, request)}

    case Enum.split_with(checked, fn {_, violations} -> violations == [] end) do
      {[], []} ->
        {:deny, %{reason: :operation_not_granted, layer: layer.kind}}

      {[], refused} ->
        {_, violations} = Enum.min_by(refused, fn {_, violations} -> length(violations) end)
        {:deny, %{reason: :not_granted, layer: layer.kind, violations: violations}}

      {covering, _} ->
        {:ok, Enum.map(covering, &elem(&1, 0))}
    end
  end

  @doc "Whether `approval` counts for this exact request at `now`, needed or not."
  @spec approved?(t(), Request.t(), Approval.t() | nil, integer()) :: boolean()
  def approved?(policy, request, %Approval{} = approval, now) do
    approval.installation == policy.installation and
      approval.generation == policy.generation and
      approval.principal == request.principal and
      approval.target == request.target and
      approval.operation == request.operation and
      approval.plan_digest == request.plan_digest and
      now < approval.expires_at and
      approver?(policy, approval.approver, request)
  end

  def approved?(_, _, nil, _), do: false
end
