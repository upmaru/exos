defmodule ExOS.Journal.Visibility do
  @moduledoc """
  Who may read which journal entry, and whose content.

  | Reader | Entries | Content |
  | --- | --- | --- |
  | Submitter with the host's `read_own` | Their own executions | Their own requests and results |
  | Any other submitter with such executions, or whom the policy names | Their own governed reads and writes | The same of these |
  | Assigned approver | An approval request they can decide now | With `journal.content.read` |
  | Operator | Every entry on the target | With `journal.content.read` |

  Host configuration or the active deployment policy names an operator. One that only
  the policy names reads the target, not the entries of the host itself.

  `journal.content.read` never widens the first column. Like `journal.read`, it needs
  both the signed scope and a permission in the host's `ExOS.Capability.Audit`
  configuration, which no route can change, so an agent cannot grant it.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias ExOS.Capability.{Approval, Approvals, Audit, Governance, Policy, Registry}
  alias ExOS.{Executions, Journal}
  alias ExOS.Executions.Execution
  alias ExOS.Gateway.Keys
  alias ExOS.Journal.{Entry, Projection}

  @enforce_keys [:caller, :operator, :own, :approver, :content, :host]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @doc "What an admitted assertion may read at this moment."
  @spec new(ExOS.Assertion.t()) :: {:ok, t()} | {:error, :forbidden}
  def new(a) do
    configured = Policy.audit_reader?(a)

    access = %__MODULE__{
      caller: a,
      operator: configured or Governance.operator_reader?(a),
      own: own(a),
      approver: approver?(a),
      content: content_granted?(a),
      host: configured and match?({:ok, %{host_id: host}} when host == a.target, Keys.current())
    }

    if access.operator or access.own != false or access.approver,
      do: {:ok, access},
      else: {:error, :forbidden}
  end

  @doc """
  What a caller could read when this was taken, to notice a later change of grants. It
  does not cover the state of single approvals, which `entry?/2` checks.
  """
  @spec rights(t()) :: term()
  def rights(%__MODULE__{operator: true}), do: :operator

  def rights(%__MODULE__{caller: a} = access) do
    grants = if access.approver, do: approvals(a), else: %{}
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(grants, [:deterministic]))
    {access.own, access.approver, digest}
  end

  @doc "Whether the caller may read this execution, its status and all of its events."
  @spec execution?(t(), Execution.t() | nil) :: boolean()
  def execution?(%__MODULE__{caller: a} = access, %Execution{} = record) do
    record.target == a.target and
      (access.operator or
         (record.gateway == a.gateway and record.principal == a.principal and
            covered?(access.own, record)))
  end

  def execution?(_, nil), do: false

  # Which of its own executions the caller may read.
  defp own(a) do
    cond do
      Executions.readable?(a) -> :all
      Executions.governed_readable?(a) -> :governed
      true -> false
    end
  end

  # Whether that covers this one.
  defp covered?(:all, _), do: true
  defp covered?(:governed, record), do: Execution.governed?(record)
  defp covered?(false, _), do: false

  @doc "A query for the executions that `execution?/2` allows."
  @spec executions(t()) :: Ecto.Query.t()
  def executions(%__MODULE__{caller: a} = access) do
    target = from x in Execution, where: x.target == ^a.target
    own = where(target, [x], x.gateway == ^a.gateway and x.principal == ^a.principal)

    cond do
      access.operator -> target
      access.own == :all -> own
      access.own == :governed -> governed(own)
      true -> where(target, [x], false)
    end
  end

  @doc "Narrows a query to what `ExOS.Executions.Execution.governed?/1` accepts."
  @spec governed(Ecto.Queryable.t()) :: Ecto.Query.t()
  def governed(executions),
    do: where(executions, [x], not is_nil(x.governed))

  @doc "Whether the caller may read the entry's metadata."
  @spec entry?(t(), Entry.t()) :: boolean()
  def entry?(%__MODULE__{operator: true} = access, entry), do: on_target?(access, entry)

  def entry?(access, entry) do
    metadata = Journal.metadata(entry)

    on_target?(access, entry) and
      ((not Map.has_key?(metadata, "approval_id") and own?(access, entry, metadata)) or
         assigned?(access, entry, metadata))
  end

  @doc """
  Whether the caller may read the entry's content. A submitter needs no grant for
  their own requests and results, including the result of an approved mutation, whose
  entry they do not see because it names the approval.
  """
  @spec content(t(), Entry.t()) :: :ok | {:error, :not_found | :content_forbidden}
  def content(access, entry) do
    own =
      entry.kind in ["request", "execution_output", "capability_outcome"] and
        on_target?(access, entry) and
        own?(access, entry, Journal.metadata(entry))

    cond do
      own -> :ok
      not entry?(access, entry) -> {:error, :not_found}
      access.content -> :ok
      true -> {:error, :content_forbidden}
    end
  end

  # An entry without a target belongs to the host. Leaving it out would break the
  # complete chain view that only an operator on the host can have.
  defp on_target?(%{caller: %{target: target}}, %{target: target}), do: true
  defp on_target?(access, %{target: nil}), do: access.operator and access.host
  defp on_target?(_, _), do: false

  defp own?(%{own: own, caller: a}, entry, %{"execution_id" => id}) when own != false do
    with true <- entry.gateway == a.gateway and entry.principal == a.principal,
         %Execution{} = record <- Projection.checked(Execution, id) do
      record.principal == a.principal and record.gateway == a.gateway and
        record.target == a.target and covered?(own, record)
    else
      _ -> false
    end
  end

  defp own?(_, _, _), do: false

  # Only while this approver could decide it. The resources are not in the metadata, so
  # compare their digest with that of each binding this approver was given.
  defp assigned?(%{approver: true, caller: a}, %{kind: "approval_requested"} = entry, m) do
    now = System.os_time(:millisecond)

    with true <- entry.principal != a.principal,
         %Approval{current_state: "pending", expires_at: expiry} when expiry > now <-
           Projection.checked(Approval, m["approval_id"]),
         %{} = resources <- Enum.find(bindings(a, m), &(digest(m, &1) == m["resources_sha256"])) do
      decidable?(a, m, resources)
    else
      _ -> false
    end
  end

  defp assigned?(_, _, _), do: false

  defp digest(m, resources), do: Approvals.resources_digest(m["approval_id"], resources)

  # The same lookup as a decision, so a withdrawn operation or package profile hides
  # the request as well.
  defp decidable?(a, %{"operation_id" => id, "contract_version" => version}, resources) do
    case Registry.resolve(id, a.target, resources) do
      {:ok, {%{contract_version: ^version} = descriptor, _}} ->
        # A policy names approvers per project, which the metadata does not hold. Until
        # the request can be matched to it, only an operator sees a governed one.
        not Governance.governed?(descriptor) and Policy.can_decide?(a, descriptor, resources)

      _ ->
        false
    end
  end

  defp bindings(a, %{"operation_id" => id, "contract_version" => version}) do
    key = {a.gateway, a.principal, a.target, id, version}

    case Application.get_env(:exos, Approvals) do
      %{^key => grants} when is_list(grants) -> for %{resources: %{} = r} <- grants, do: r
      _ -> []
    end
  end

  defp approver?(a), do: "approvals.decide" in a.scopes and approvals(a) != %{}

  # The approval grants of this caller on the target, by operation.
  defp approvals(a) do
    case Application.get_env(:exos, Approvals) do
      %{} = grants ->
        Map.filter(grants, fn {key, _} ->
          match?({_, _, _, _, _}, key) and
            Enum.take(Tuple.to_list(key), 3) == [a.gateway, a.principal, a.target]
        end)

      _ ->
        %{}
    end
  end

  defp content_granted?(a) do
    key = {a.gateway, a.principal, a.target}

    with true <- "journal.content.read" in a.scopes,
         %{^key => permissions} when is_list(permissions) <- Application.get_env(:exos, Audit) do
      "journal.content.read" in permissions
    else
      _ -> false
    end
  end
end
