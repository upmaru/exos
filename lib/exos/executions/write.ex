defmodule ExOS.Executions.Write do
  @moduledoc """
  The intake check of a governed write, before anything is recorded or the provider is
  contacted. The caller chooses the input within the contract and the deployment policy.

  A refusal for a missing permission never says which one it was.
  """

  alias ExOS.{Capability, Executions}
  alias ExOS.Capability.{Governance, Registry}
  alias ExOS.Executions.Submission

  @max_projects 32
  @scopes ["executions.submit", "executions.read", "executions.mutate"]

  @doc "The contract of the governed write that a step names, or `nil` for any other step."
  @spec contract(Submission.t()) :: Capability.descriptor() | nil
  def contract(%Submission{operation_id: id}) do
    case Registry.resolve(id) do
      {:ok, {%{governed: true, effects: :destructive} = descriptor, _}} -> descriptor
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @spec check(map(), Submission.t(), Capability.descriptor()) ::
          :ok | {:error, Executions.refusal()}
  def check(a, %Submission{input: input} = step, descriptor) do
    with true <- step.contract_version == descriptor.contract_version,
         [] <- @scopes -- a.scopes,
         [_ | _] = projects <- Governance.projects(a, descriptor) do
      cond do
        Capability.accepts?(descriptor, input) -> allowed(input["project"] in projects)
        only_project_missing?(input, descriptor, projects) -> project_required(projects)
        true -> refuse(:invalid_input)
      end
    else
      _ -> allowed(false)
    end
  end

  defp allowed(true), do: :ok
  defp allowed(false), do: refuse(:execution_forbidden)

  defp project_required(projects) do
    {:error, refusal} = refuse(:project_required)
    {named, rest} = Enum.split(projects, @max_projects)
    {:error, Map.merge(refusal, %{projects: named, more: rest != []})}
  end

  defp refuse(code), do: {:error, %{code: code, evidence: %{}}}

  defp only_project_missing?(input, descriptor, [project | _]) do
    not Map.has_key?(input, "project") and
      Capability.accepts?(descriptor, Map.put(input, "project", project))
  end
end
