defmodule ExOS.Policy.OwnerGrants do
  @moduledoc """
  What a verified caller may do with the policy of a host in `baseline` mode.

  The caller comes from an admitted assertion. Nothing here depends on HTTP, so every
  way to apply owner grants goes through `replace/3`.

  | Caller | Reads | Replaces owner grants |
  | --- | --- | --- |
  | An owner that the baseline designates | Everything, with `policy.read` | With `policy.write` |
  | An operator reader | Which revisions are active, with `policy.read` and `journal.read` | No |
  | Anyone else | Nothing | No |
  """

  alias ExOS.Capability.{Governance, Policy}
  alias ExOS.Policy.{Containment, Document, Revision, Store}
  alias ExOS.Repo

  @type caller :: %{
          gateway: String.t(),
          principal: String.t(),
          target: String.t(),
          scopes: [String.t()],
          deadline: integer()
        }

  @type refusal ::
          Store.refusal() | {:error, :policy_forbidden | {:scope_missing, String.t()}}

  @doc """
  Activates `document`, the exact bytes the caller signed, as the new owner grants.
  `metadata` goes into the journal entry of the change.
  """
  @spec replace(caller(), binary(), map()) ::
          {:ok, %{result: :activated | :unchanged, revision: pos_integer(), digest: String.t()}}
          | refusal()
  def replace(caller, document, metadata \\ %{}) do
    request = caller |> Map.take([:gateway, :target, :deadline]) |> Map.put(:metadata, metadata)

    with :ok <- scope(caller, "policy.write"),
         {:ok, result} <- Store.activate_owner_grants(document, caller.principal, request),
         {:ok, %{revision: revision, digest: digest}} <- Document.parse(document) do
      {:ok, %{result: result, revision: revision, digest: digest}}
    else
      {:error, :policy_not_owner} -> {:error, :policy_forbidden}
      error -> error
    end
  end

  @doc """
  Reports the stored documents and whether they are in force. An owner can read them
  while they are not, to see why.
  """
  @spec read(caller()) :: {:ok, map()} | refusal()
  def read(caller) do
    with :ok <- scope(caller, "policy.read"),
         {:ok, stored} <- Store.snapshot(),
         :ok <- served(stored, caller) do
      baseline = Enum.find(stored.documents, &(&1.kind == :baseline))
      owner_grants = Enum.find(stored.documents, &(&1.kind == :owner_grants))

      cond do
        baseline != nil and caller.principal in baseline.owners ->
          {:ok, report(stored, full(stored, baseline), granted(stored, owner_grants, baseline))}

        Policy.audit_reader?(caller) or Governance.operator_reader?(caller) ->
          {:ok, report(stored, summary(baseline), summary(owner_grants))}

        true ->
          {:error, :policy_forbidden}
      end
    end
  rescue
    _ -> {:error, :policy_unavailable}
  end

  defp scope(%{scopes: scopes}, scope),
    do: if(scope in scopes, do: :ok, else: {:error, {:scope_missing, scope}})

  defp served(%{mode: mode}, _) when mode != :baseline, do: {:error, :policy_wrong_mode}
  defp served(%{target: target}, %{target: target}), do: :ok
  defp served(_, _), do: {:error, :policy_wrong_target}

  defp report(stored, baseline, owner_grants) do
    {status, identity} =
      case stored.policy do
        {:ok, policy} -> {:active, ExOS.Policy.identity(policy)}
        {:error, reason} -> {reason, nil}
      end

    %{
      mode: stored.mode,
      target: stored.target,
      status: status,
      policy: identity,
      baseline: baseline,
      owner_grants: owner_grants
    }
  end

  defp summary(nil), do: nil

  defp summary(document),
    do: Map.take(document, [:issuer, :revision, :digest, :not_before, :expires_at])

  defp full(stored, document) do
    row =
      Repo.get_by!(Revision,
        installation_id: stored.installation,
        kind: document.kind,
        revision: document.revision
      )

    document
    |> summary()
    |> Map.merge(%{activated_at: row.activated_at, document: Jason.decode!(row.document)})
  end

  # Evaluation takes the intersection, so these entries have no effect. The owner sees
  # them instead of a grant that seems to work.
  defp granted(_, nil, _), do: nil

  defp granted(stored, owner_grants, baseline) do
    stored
    |> full(owner_grants)
    |> Map.put(:not_permitted, Containment.excess(owner_grants, baseline))
  end
end
