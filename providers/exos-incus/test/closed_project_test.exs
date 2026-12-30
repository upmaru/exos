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

  # The provider asks Incus about the create again, and it is still open.
  defp still_followed(incus, provider) do
    asked = Incus.waits(incus)
    eventually(fn -> Incus.waits(incus) > asked + 1 end)
    assert %{"stage" => "accepted", "native_ref" => @ref} = stored(provider)
  end

  # Only the stored receipt counts, because reading it over the socket asks Incus.
  defp ends_as(incus, provider, result) do
    eventually(fn -> stored(provider)["stage"] != "accepted" end)

    assert %{"stage" => "completed", "native_ref" => @ref, "error" => nil} =
             receipt = stored(provider)

    assert receipt["result"]["status"] == result
    assert length(Incus.writes(incus)) == 1
  end

  for {status, result} <- [{200, "completed"}, {400, "failed"}] do
    test "an accepted create is followed until it ends as #{result}" do
      {incus, provider} = closed_after_acceptance()
      # The project is closed for everything new.
      assert {422, _, %{"error" => %{"refusal" => refusal}}} = plan(provider)
      assert refusal["kind"] == "project_not_allowed"

      still_followed(incus, provider)
      Incus.finish(incus, unquote(status))
      ends_as(incus, provider, unquote(result))
    end
  end

  test "an accepted create is followed by a provider that starts afterwards" do
    {incus, provider} = closed_after_acceptance()
    provider = restart(provider, incus)
    still_followed(incus, provider)
    Incus.finish(incus)
    ends_as(incus, provider, "completed")
  end

  test "reading the receipt of an accepted create finds its end" do
    {incus, provider} = closed_after_acceptance()
    assert %{"stage" => "accepted"} = receipt!(receipt(provider))
    Incus.finish(incus)
    assert %{"stage" => "completed", "native_ref" => @ref} = receipt!(receipt(provider))
    ends_as(incus, provider, "completed")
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
