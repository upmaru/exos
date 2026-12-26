defmodule ExOS.Web.PolicyController do
  @moduledoc """
  Reads the deployment policy and replaces the owner grants for admitted gateway calls.
  `ExOS.Policy.OwnerGrants` decides who may do what.
  """
  use Phoenix.Controller, formats: [:json], log: false

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Policy.OwnerGrants
  alias ExOS.Web.AdmissionController

  @refusals %{
    unsupported_execution_api: {400, "unsupported version or enrollment mode"},
    policy_malformed: {400, "the document is not a valid exos-policy/1 document"},
    policy_format_unsupported: {400, "the document has another policy format"},
    policy_forbidden: {403, "policy access denied"},
    policy_wrong_mode: {409, "the policy of this host is not in baseline mode"},
    policy_incomplete: {409, "no baseline is installed"},
    policy_baseline_not_valid: {409, "the baseline has expired or is not valid yet"},
    policy_clock_unreliable: {409, "the policy waits for the provisioner because of the clock"},
    policy_older: {409, "a higher revision has been used"},
    policy_revision_conflict: {409, "this revision was used for another document"},
    policy_wrong_kind: {422, "the document does not contain owner grants"},
    policy_wrong_issuer: {422, "the issuer is not the caller"},
    policy_wrong_target: {422, "the policy of this host is for another target"},
    policy_not_valid: {422, "the document has expired or is not valid yet"},
    policy_outside_baseline: {422, "the baseline does not allow every entry"}
  }

  def show(conn, _), do: serve(conn, &read/1)

  # The read may have waited for the database until after the deadline.
  defp read(assertion) do
    report = OwnerGrants.read(assertion)
    if expired?(assertion), do: {:error, :assertion_expired}, else: report
  end

  # The document is the signed body, byte for byte, not its decoded form.
  def replace(conn, _) do
    %{body: document, journal_sequence: sequence} = conn.assigns.admitted
    metadata = %{"admission_sequence" => sequence}
    serve(conn, &OwnerGrants.replace(&1, document, metadata))
  end

  defp serve(%{assigns: %{admitted: %{assertion: a}}} = conn, action) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    cond do
      a.api_version != "1" or not is_nil(a.generation) ->
        refuse(conn, :unsupported_execution_api)

      expired?(a) ->
        refuse(conn, :assertion_expired)

      true ->
        reply(conn, action.(a))
    end
  end

  defp expired?(assertion), do: assertion.deadline <= System.os_time(:millisecond)

  defp reply(conn, {:ok, response}), do: json(conn, response)

  defp reply(conn, {:error, {:outside_baseline, entries}}),
    do: refuse(conn, :policy_outside_baseline, %{entries: entries})

  defp reply(conn, {:error, {:scope_missing, scope}}) do
    Admission.refused(conn.assigns.admitted, :scope_missing)
    AdmissionController.refused(conn, Error.new(:scope_missing, scope: scope))
  end

  defp reply(conn, {:error, :clock_unreliable}), do: refuse(conn, :policy_clock_unreliable)
  defp reply(conn, {:error, code}), do: refuse(conn, code)

  defp refuse(conn, code, details \\ %{})

  defp refuse(conn, :assertion_expired, _) do
    Admission.refused(conn.assigns.admitted, :assertion_expired)
    AdmissionController.refused(conn, Error.new(:assertion_expired))
  end

  defp refuse(conn, code, details) when is_map_key(@refusals, code) do
    {status, message} = Map.fetch!(@refusals, code)
    error(conn, status, Map.merge(details, %{code: code, message: message, retryable: false}))
  end

  # The change may have committed even so. A repeat with the same document is safe.
  defp refuse(conn, _, _) do
    message = "the policy cannot be read or changed now"
    error(conn, 503, %{code: :policy_unavailable, message: message, retryable: true})
  end

  defp error(conn, status, error) do
    Admission.refused(conn.assigns.admitted, error.code)
    conn |> put_status(status) |> json(%{error: error})
  end
end
