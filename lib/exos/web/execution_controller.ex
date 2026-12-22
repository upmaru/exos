defmodule ExOS.Web.ExecutionController do
  @moduledoc "Single-step submissions and own-execution receipts for admitted gateway calls."
  use Phoenix.Controller, formats: [:json], log: false

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Executions
  alias ExOS.Web.AdmissionController

  @errors %{
    invalid_submission: {400, "expected one execution step"},
    unsupported_execution_api: {400, "unsupported version or enrollment mode"},
    execution_forbidden: {403, "execution access denied"},
    execution_not_found: {404, "execution not found"},
    dispatch_conflict: {409, "dispatch ID is unavailable"}
  }

  def create(%{assigns: %{admitted: admission}} = conn, _) do
    case Executions.submit(admission, conn.body_params) do
      {:ok, execution} ->
        conn
        |> put_resp_header("location", "/executions/" <> execution.id)
        |> put_resp_header("cache-control", "no-store")
        |> put_status(submission_status(execution.outcome_code))
        |> json(receipt(execution))

      {:error, code} ->
        refuse(conn, code)
    end
  end

  def create(conn, _), do: refuse(conn, :forwarded_request_invalid)

  def show(%{assigns: %{admitted: admission}} = conn, _) do
    case Executions.fetch(admission, conn.path_params["id"]) do
      {:ok, execution} ->
        conn |> put_resp_header("cache-control", "no-store") |> json(receipt(execution))

      {:error, code} ->
        refuse(conn, code)
    end
  end

  def show(conn, _), do: refuse(conn, :forwarded_request_invalid)

  defp submission_status(code) when code in [nil, "ok"], do: 202
  defp submission_status("invalid_input"), do: 400
  defp submission_status("approval_required"), do: 403
  defp submission_status(code) when code in ["unavailable", "not_found"], do: 404
  defp submission_status("limit_exceeded"), do: 429
  defp submission_status("reader_key_unavailable"), do: 503
  defp submission_status(_), do: 500

  defp receipt(e) do
    %{
      execution_id: e.id,
      stage: e.stage,
      deadline: e.deadline,
      journal_sequence: e.journal_sequence,
      steps: [%{step_id: e.step_id, stage: e.stage}]
    }
    |> outcome(e)
  end

  defp outcome(receipt, %{stage: stage}) when stage in ["recorded", "not_submitted"], do: receipt

  defp outcome(receipt, e) do
    receipt = Map.put(receipt, :correlation_id, e.id)

    cond do
      is_map(e.result) -> Map.put(receipt, :result, e.result)
      e.outcome_code in [nil, "ok"] -> receipt
      true -> Map.put(receipt, :error, %{code: e.outcome_code, retryable: false})
    end
  end

  defp refuse(conn, code) when is_map_key(@errors, code) do
    {status, message} = Map.fetch!(@errors, code)
    Admission.refused(conn.assigns.admitted, code)

    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message, retryable: false}})
  end

  defp refuse(conn, code) do
    if code in [:assertion_expired, :reader_key_unavailable],
      do: Admission.refused(conn.assigns.admitted, code)

    AdmissionController.refused(conn, Error.new(code))
  end
end
