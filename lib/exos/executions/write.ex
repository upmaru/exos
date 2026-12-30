defmodule ExOS.Executions.Write do
  @moduledoc """
  The intake check of a governed write, before anything is recorded or the provider is
  contacted. The caller chooses the input within the contract and the deployment policy.

  A refusal for a missing permission never says which one it was.
  """

  alias ExOS.{Capability, Executions}
  alias ExOS.Capability.{Governance, Registry}
  alias ExOS.Executions.Submission
  alias ExOS.Providers.Writes

  @max_projects 32
  @scopes ["executions.submit", "executions.read", "executions.mutate"]

  @typedoc "The descriptor, and the module of ExOS core or the provider that has it."
  @type contract :: {Capability.descriptor(), module() | Writes.t()}

  @doc "The contract of the governed write that a step names, or `nil` for any other step."
  @spec contract(String.t(), Submission.t()) :: contract() | nil
  def contract(target, %Submission{operation_id: id, input: input}) do
    case Registry.resolve(id, target, input) do
      {:ok, {%{governed: true, effects: :destructive}, _} = contract} -> contract
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @spec check(map(), Submission.t(), contract()) :: :ok | {:error, Executions.refusal()}
  def check(a, %Submission{input: input} = step, {descriptor, _} = contract) do
    with true <- step.contract_version == descriptor.contract_version,
         [] <- @scopes -- a.scopes,
         [_ | _] = namespaces <- Governance.namespaces(a, descriptor) do
      cond do
        # First, because a provider's contract need not require the namespace.
        only_namespace_missing?(input, contract, namespaces) -> project_required(namespaces)
        accepts?(contract, input) -> allowed(input[descriptor.namespace_field] in namespaces)
        true -> refuse(:invalid_input)
      end
    else
      _ -> allowed(false)
    end
  end

  defp allowed(true), do: :ok
  defp allowed(false), do: refuse(:execution_forbidden)

  # The answer has the word of Incus, whatever the contract calls its field.
  defp project_required(namespaces) do
    {:error, refusal} = refuse(:project_required)
    {named, rest} = Enum.split(namespaces, @max_projects)
    {:error, Map.merge(refusal, %{projects: named, more: rest != []})}
  end

  defp refuse(code), do: {:error, %{code: code, evidence: %{}}}

  defp only_namespace_missing?(input, {%{namespace_field: field}, _} = contract, [name | _]) do
    is_map(input) and not Map.has_key?(input, field) and
      accepts?(contract, Map.put(input, field, name))
  end

  defp accepts?({descriptor, source}, input), do: Capability.accepts?(descriptor, source, input)
end
