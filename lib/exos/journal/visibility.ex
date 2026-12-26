defmodule ExOS.Journal.Visibility do
  @moduledoc """
  Who may read which journal entry, and whose content.

  | Reader | Entries | Content |
  | --- | --- | --- |
  | Submitter | Their own executions | Their own requests and results |
  | Assigned approver | An approval request they can decide now | With `journal.content.read` |
  | Operator | Every entry on the target | With `journal.content.read` |

  Host configuration or the active deployment policy names an operator. One that only
  the policy names reads the target, not the entries of the host itself.

  `journal.content.read` never widens the first column. Like `journal.read`, it needs
  both the signed scope and a permission in the host's `ExOS.Capability.Audit`
  configuration, which no route can change, so an agent cannot grant it.
  """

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
      own: Executions.readable?(a),
      approver: approver?(a),
      content: content_granted?(a),
      host: configured and match?({:ok, %{host_id: host}} when host == a.target, Keys.current())
    }

    if access.operator or access.own or access.approver,
      do: {:ok, access},
      else: {:error, :forbidden}
  end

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

  defp own?(%{own: true, caller: a}, entry, %{"execution_id" => id}) do
    with true <- entry.gateway == a.gateway and entry.principal == a.principal,
         %Execution{} = record <- Projection.checked(Execution, id) do
      record.principal == a.principal and record.gateway == a.gateway and
        record.target == a.target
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
         %Approval{decision: nil, expiry_sequence: nil, expires_at: expiry} when expiry > now <-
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

  defp approver?(a) do
    grants = Application.get_env(:exos, Approvals)

    "approvals.decide" in a.scopes and is_map(grants) and
      Enum.any?(Map.keys(grants), fn key ->
        match?({_, _, _, _, _}, key) and
          Enum.take(Tuple.to_list(key), 3) == [a.gateway, a.principal, a.target]
      end)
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
