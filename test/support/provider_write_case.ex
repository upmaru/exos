defmodule ExOS.ProviderWriteCase do
  @moduledoc """
  The create of a provider through the signed routes. Tests bring the provider: a script
  (`ExOS.ScriptedProvider`), or the packaged one in a BEAM of its own (`ExOS.IncusStand`).
  """
  import ExOS.GatewayFixtures, only: [host_id: 0]
  import ExOS.GovernedWriteCase, only: [body: 2, entries: 1]
  import ExUnit.Callbacks

  alias ExOS.Capability.{Approval, Audit, Governance}
  alias ExOS.{GovernedFixture, PolicyFixtures, Repo, ScriptedProvider}
  alias ExOS.Policy.Store
  alias ExOS.Providers.Writes

  @operation ScriptedProvider.operation()

  defmacro __using__(_) do
    quote do
      use ExOS.GovernedWriteCase
      import ExOS.{ProviderWriteCase, ScriptedProvider}
      setup :provider_writes
    end
  end

  @doc "The host's entry and a policy for the create, which `owner` approves."
  def provider_writes(_) do
    for key <- [Writes, Audit] do
      saved = Application.fetch_env(:exos, key)
      on_exit(fn -> restore(key, saved) end)
    end

    allow_host(["agents"])
    grant()
    :ok
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:exos, key, value)
  defp restore(key, :error), do: Application.delete_env(:exos, key)

  def allow_host(projects) do
    entries = %{{"macus", host_id(), @operation, "1"} => projects}
    Application.put_env(:exos, Governance, entries)
  end

  @doc "Activates policy documents that let `agent:claude` create in `agents`."
  def grant(changes \\ %{}, documents \\ %{}) do
    grant =
      PolicyFixtures.grant(
        Map.merge(
          %{
            "image_remotes" => ["local", "images"],
            "images" => [PolicyFixtures.fingerprint(), String.duplicate("a", 63) <> "1"]
          },
          changes
        )
      )

    approver = %{
      "principals" => ["owner"],
      "targets" => [host_id()],
      "operations" => [@operation],
      "projects" => ["agents"]
    }

    revision = System.unique_integer([:positive, :monotonic]) + 1
    fields = %{"revision" => revision, "grants" => [grant], "approvers" => [approver]}
    fields = Map.merge(fields, documents)
    {:ok, :activated} = Store.activate(GovernedFixture.document("baseline", fields))

    {:ok, :activated} =
      Store.activate_owner_grants(GovernedFixture.document("owner_grants", fields), "owner")
  end

  @doc "The time that a submission has, in milliseconds."
  def submit_within(ms), do: Application.put_env(:exos, Writes, submit_ms: ms)

  @doc "Every approval from here on expires after a second, which is enough to give it."
  def expire_soon do
    Application.put_env(:exos, :approval_ttl_ms, 1_000)
    on_exit(fn -> Application.delete_env(:exos, :approval_ttl_ms) end)
  end

  @doc "Waits until the approval of this write has expired."
  def expired(id) do
    %{expires_at: expiry} = Repo.get!(Approval, id)
    ScriptedProvider.until(fn -> System.os_time(:millisecond) > expiry end)
  end

  @doc "The body of a submission of the create."
  def create(input \\ %{"project" => "agents", "name" => "web"}, changes \\ %{}),
    do: body(input, Map.merge(%{"operation_id" => @operation}, changes))

  @doc "The journal of one execution, as the kinds and codes of its entries."
  def journal(id) do
    for kind <-
          ~w(execution_recorded approval_requested capability_intent capability_accepted capability_outcome capability_reconciled execution_not_submitted),
        %{"execution_id" => ^id} = m <- entries(kind),
        do: {kind, m["code"]}
  end
end
