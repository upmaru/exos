defmodule ExOS.Incus.ClosedProjectTest do
  @moduledoc """
  What becomes of a create when its project is taken off the provider's certificate. The
  scripted Incus names the source of its answers to such a certificate.
  """
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  alias ExOS.Incus.ScriptedIncus, as: Incus

  @ref %{"operation_id" => Incus.operation(), "project" => "agents"}

  defp receipt!({200, _, %{"receipt" => receipt}}), do: receipt

  # A create that Incus accepted and that still runs, in a project that was closed since.
  defp closed_after_acceptance do
    incus = Incus.start()
    provider = provider(incus)
    receipt = receipt!(submit(provider, admitted(provider)))
    assert %{"stage" => "accepted", "native_ref" => @ref} = receipt
    Incus.close_projects(incus)
    {incus, provider}
  end

  # Incus refuses each question about the create, and the provider asks again.
  defp still_asked(incus, provider) do
    asked = Incus.waits(incus)
    eventually(fn -> Incus.waits(incus) > asked + 1 end)
    assert %{"stage" => "accepted", "native_ref" => @ref} = stored(provider)
  end

  # Only the stored receipt counts, because reading it over the socket asks Incus.
  defp ended(incus, provider) do
    eventually(fn -> stored(provider)["stage"] != "accepted" end)
    assert length(Incus.writes(incus)) == 1
    stored(provider)
  end

  # What Incus knows about the create from now on: its status, or nothing.
  defp operation(incus, status),
    do: Incus.change(incus, [:operations, Incus.operation()], status)

  for {status, result} <- [{200, "completed"}, {400, "failed"}] do
    test "the provider does not learn that an accepted create #{result}" do
      {incus, provider} = closed_after_acceptance()
      # The project is closed for everything new.
      assert {422, _, %{"error" => %{"refusal" => refusal}}} = plan(provider)
      assert refusal["kind"] == "project_not_allowed"

      still_asked(incus, provider)
      operation(incus, unquote(status))
      still_asked(incus, provider)
      operation(incus, nil)

      assert %{"stage" => "indeterminate", "native_ref" => @ref, "result" => nil} =
               receipt = ended(incus, provider)

      assert receipt["error"]["kind"] == "unknown_outcome"
    end

    test "it learns that the create #{result} if the project is opened again in time" do
      {incus, provider} = closed_after_acceptance()
      still_asked(incus, provider)
      Incus.change(incus, [:certificates, "provider", "projects"], ["agents"])
      operation(incus, unquote(status))

      assert %{"stage" => "completed", "native_ref" => @ref, "error" => nil} =
               receipt = ended(incus, provider)

      assert receipt["result"]["status"] == unquote(result)
    end
  end

  test "a provider that starts afterwards does not learn the end either" do
    {incus, provider} = closed_after_acceptance()
    provider = restart(provider, incus)
    still_asked(incus, provider)
    operation(incus, nil)
    assert %{"stage" => "indeterminate", "native_ref" => @ref} = ended(incus, provider)
  end

  test "reading the receipt says what is known" do
    {incus, provider} = closed_after_acceptance()
    assert %{"stage" => "accepted", "native_ref" => @ref} = receipt!(receipt(provider))
    operation(incus, nil)
    assert %{"stage" => "indeterminate", "native_ref" => @ref} = receipt!(receipt(provider))
  end

  test "a create that was admitted before and submitted afterwards is not sent" do
    incus = Incus.start()
    provider = provider(incus)
    admitted = admitted(provider)
    Incus.close_projects(incus)

    receipt = receipt!(submit(provider, admitted))
    assert %{"stage" => "not_submitted", "native_ref" => nil, "result" => nil} = receipt
    assert receipt["error"]["kind"] == "project_not_allowed"
    assert Incus.writes(incus) == []
    assert stored(provider) == receipt
  end

  test "a create that Incus itself refuses, after the provider's own check, is not submitted" do
    incus = Incus.start()
    provider = provider(incus)
    admitted = admitted(provider)

    # The project is closed after the provider's last question and before its create.
    Incus.change(incus, [:before], fn {method, _, _, _} ->
      if method == "POST", do: Incus.close_projects(incus)
    end)

    receipt = receipt!(submit(provider, admitted))
    assert %{"stage" => "not_submitted", "native_ref" => nil, "result" => nil} = receipt
    assert receipt["error"]["kind"] == "native"
    assert [{"POST", "/1.0/instances", %{"project" => "agents"}, _}] = Incus.writes(incus)
    assert stored(provider) == receipt
  end
end
