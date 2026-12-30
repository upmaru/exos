defmodule ExOS.Capability.Policy do
  @moduledoc """
  Host policy for trusted adapters. A binding contains all resource identifiers
  for a single grant. Never combine permissions or fields from different grants.

  A governed write has another kind of entry, for a gateway, target, operation, contract
  version and namespace. It names no caller, because the deployment policy does.
  """

  alias ExOS.{Capability, Dispatcher}
  alias ExOS.Capability.Governance
  alias ExOS.Package.Adapter

  @doc "Returns the complete resource bindings authorized for this caller and operation."
  def bindings(%{scopes: scopes} = caller, descriptor) do
    with true <- permits?(scopes, descriptor.permissions),
         [_ | _] = grants <- host_bindings(caller, descriptor, Dispatcher) do
      Enum.filter(grants, &Adapter.active?(descriptor, caller.target, &1))
    else
      _ -> []
    end
  end

  def bindings(_, _), do: []

  # The signed scopes are immutable during the call, but host grants can
  # change while admission waits for the journal writer.
  def requester_granted?(identity, descriptor, resources) do
    resources in host_bindings(identity, descriptor, Dispatcher)
  end

  defp host_bindings(caller, %{governed: true, effects: :destructive} = descriptor, Dispatcher) do
    with {:ok, %{gateway: gateway, target: target}} <- identity(caller),
         key = {gateway, target, descriptor.operation_id, descriptor.contract_version},
         %{^key => namespaces} when length(namespaces) in 1..64 <-
           Application.get_env(:exos, Governance, %{}) do
      for namespace <- namespaces,
          resources = %{descriptor.namespace_field => namespace},
          valid_binding?(resources, descriptor),
          do: resources
    else
      _ -> []
    end
  end

  defp host_bindings(caller, descriptor, source) do
    with {:ok, identity} <- identity(caller),
         key =
           {identity.gateway, identity.principal, identity.target, descriptor.operation_id,
            descriptor.contract_version},
         %{^key => grants} <- Application.get_env(:exos, source, %{}) do
      permitted_resources(grants, descriptor)
    else
      _ -> []
    end
  end

  def can_decide?(%{scopes: scopes} = caller, descriptor, input) do
    permits?(scopes, ["approvals.decide"]) and approver_granted?(caller, descriptor, input)
  end

  def can_decide?(_, _, _), do: false

  @doc """
  Whether the host lets this principal approve. The deployment policy alone names the
  approvers of a governed write, so the host allows everybody there, and
  `ExOS.Capability.Governance` decides.
  """
  def approver_granted?(_, %{governed: true}, _), do: true

  def approver_granted?(identity, descriptor, input) do
    decision = %{descriptor | permissions: ["approvals.decide"]}

    Map.take(input, descriptor.resource_fields) in host_bindings(
      identity,
      decision,
      ExOS.Capability.Approvals
    )
  end

  # The original permission list applies only to explicitly resource-independent reads.
  defp permitted_resources(permissions, %{resource_fields: []} = descriptor) do
    if permits?(permissions, descriptor.permissions), do: [%{}], else: []
  end

  defp permitted_resources(grants, descriptor) when length(grants) in 1..64 do
    for %{permissions: permissions, resources: resources} = grant <- grants,
        map_size(grant) == 2,
        permits?(permissions, descriptor.permissions),
        valid_binding?(resources, descriptor),
        do: resources
  end

  defp permitted_resources(_, _), do: []

  defp permits?(available, required) do
    Capability.permissions?(available) and Enum.all?(required, &(&1 in available))
  end

  defp valid_binding?(resources, %{resource_fields: fields, input_schema: schema})
       when map_size(resources) == length(fields) do
    Enum.all?(fields, fn field ->
      value = Map.get(resources, field)
      identifier?(value) and byte_size(value) <= schema["properties"][field]["maxLength"]
    end)
  end

  defp valid_binding?(_, _), do: false

  @doc false
  def identifier?(value) do
    is_binary(value) and byte_size(value) <= 128 and
      Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9._:-]*\z/, value)
  end

  @doc false
  def identity(%{gateway: gateway, principal: principal, target: target} = caller)
      when is_binary(principal) and byte_size(principal) in 1..256 do
    if identifier?(gateway) and identifier?(target) and
         Regex.match?(~r/\A[A-Za-z0-9._:@\/+-]+\z/, principal) do
      {:ok, Map.take(caller, [:gateway, :principal, :target])}
    else
      :error
    end
  end

  def identity(_), do: :error

  @doc "Operator access requires a separate target grant and authenticated scope."
  def audit_reader?(%{scopes: scopes} = caller) do
    with {:ok, identity} <- identity(caller),
         true <- permits?(scopes, ["journal.read"]),
         key = {identity.gateway, identity.principal, identity.target},
         %{^key => permissions} <- Application.get_env(:exos, ExOS.Capability.Audit, %{}) do
      permits?(permissions, ["journal.read"])
    else
      _ -> false
    end
  end

  def audit_reader?(_), do: false
end
