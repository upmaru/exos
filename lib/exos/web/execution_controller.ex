defmodule ExOS.Web.ExecutionController do
  @moduledoc "Single-step submissions and own-execution receipts for admitted gateway calls."
  use Phoenix.Controller, formats: [:json], log: false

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
        |> put_status(202)
        |> json(receipt(execution))

      {:error, code} ->
        refuse(conn, code)
    end
  end

  def create(conn, _), do: refuse(conn, :forwarded_request_invalid)

  def show(%{assigns: %{admitted: admission}} = conn, _) do
    case Executions.fetch(admission, conn.path_params["id"]) do
      {:ok, execution} -> json(conn, receipt(execution))
      {:error, code} -> refuse(conn, code)
    end
  end

  def show(conn, _), do: refuse(conn, :forwarded_request_invalid)

  defp receipt(e) do
    %{
      execution_id: e.id,
      stage: e.stage,
      deadline: e.deadline,
      journal_sequence: e.journal_sequence,
      steps: [%{step_id: e.step_id, stage: e.stage}]
    }
  end

  defp refuse(conn, code) when is_map_key(@errors, code) do
    {status, message} = Map.fetch!(@errors, code)

    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message, retryable: false}})
  end

  defp refuse(conn, code), do: AdmissionController.refused(conn, Error.new(code))
end
