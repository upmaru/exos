defmodule ExOS.Web.ExecutionController do
  @moduledoc """
  Single-step submissions, receipts, decisions of approvers, the target snapshot and
  replay of committed events for admitted gateway calls.
  """
  use Phoenix.Controller, formats: [:json], log: false

  alias ExOS.Admission
  alias ExOS.Admission.Error
  alias ExOS.Capability.Namespace
  alias ExOS.Executions
  alias ExOS.Executions.{Events, Execution, Snapshot}
  alias ExOS.Web.{AdmissionController, Cursor}

  @errors %{
    invalid_submission: {400, "expected one execution step"},
    unsupported_execution_api: {400, "unsupported version or enrollment mode"},
    invalid_input: {400, "the input does not fit the operation's contract"},
    project_required: {400, "name one of the projects"},
    execution_forbidden: {403, "execution access denied"},
    execution_not_readable: {403, "the submission is recorded, but you may not read it"},
    execution_not_found: {404, "execution not found"},
    dispatch_conflict: {409, "dispatch ID is unavailable"},
    invalid_decision: {400, "expected a step, the digest of its plan and a decision"},
    approval_refused: {403, "you cannot decide on this execution"},
    plan_mismatch: {409, "the request is about another step or plan"},
    already_decided: {409, "the request was decided already"},
    approval_closed: {409, "the request no longer waits for a decision"},
    plan_not_allowed: {409, "the policy no longer allows this plan"},
    invalid_cursor: {400, "the query does not hold a valid cursor"},
    invalid_request: {400, "the query does not name one namespace of a target you can read"},
    snapshot_expired: {410, "start again from the first page"}
  }

  def create(%{assigns: %{admitted: admission}} = conn, _) do
    case Executions.submit(admission, conn.body_params) do
      {:ok, execution} ->
        conn
        |> put_resp_header("location", "/executions/" <> execution.id)
        |> put_resp_header("cache-control", "no-store")
        |> put_status(submission_status(execution))
        |> json(receipt(execution))

      {:error, code} ->
        refuse(conn, code, fn -> Executions.refused_namespace(admission, conn.body_params) end)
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

  def decide(%{assigns: %{admitted: admission}} = conn, _) do
    case Executions.decide(admission, conn.path_params["id"], conn.body_params) do
      {:ok, decision} -> conn |> put_resp_header("cache-control", "no-store") |> json(decision)
      {:error, code} -> refuse(conn, code, fn -> decided_namespace(admission, conn) end)
    end
  end

  def decide(conn, _), do: refuse(conn, :forwarded_request_invalid)

  def index(%{assigns: %{admitted: %{assertion: a}}} = conn, _) do
    result =
      case conn.query_string do
        "next=" <> next when byte_size(next) in 1..4_096 -> Snapshot.page(a, {:next, next})
        query -> first_page(a, query)
      end

    case result do
      {:ok, page} ->
        reply({:ok, %{page | executions: Enum.map(page.executions, &receipt/1)}}, conn)

      error ->
        reply(error, conn)
    end
  end

  defp first_page(a, query) do
    with {:ok, _, filter} <- Cursor.parse(query, ~w(namespace target)),
         do: Snapshot.page(a, filter)
  end

  def events(conn, _), do: replay(conn, "executions:" <> conn.path_params["id"], ~w(after))

  def activity(%{assigns: %{admitted: %{assertion: a}}} = conn, _),
    do: replay(conn, "activity:" <> a.target, ~w(after namespace target))

  # The names and payloads are those of the channel's pushes.
  defp replay(%{assigns: %{admitted: %{assertion: a}}} = conn, topic, fields) do
    with {:ok, cursor, filter} <- Cursor.parse(conn.query_string, fields),
         {:ok, page} <- Events.page(a, topic, cursor, filter) do
      events = for {name, payload} <- page.events, do: %{event: name, payload: payload}
      body = %{events: events, after: page.after, more: page.more}
      {:ok, if(filter, do: Map.put(body, :filtered, true), else: body)}
    end
    |> reply(conn)
  end

  # The read may have waited for the database until after the deadline.
  defp reply({:ok, body}, conn) do
    if conn.assigns.admitted.assertion.deadline > System.os_time(:millisecond),
      do: conn |> put_resp_header("cache-control", "no-store") |> json(body),
      else: refuse(conn, :assertion_expired)
  end

  defp reply({:gap, through}, conn) do
    Admission.refused(conn.assigns.admitted, :activity_gap)
    AdmissionController.refused(conn, Error.new(:activity_gap, pruned_through: through))
  end

  defp reply({:unavailable, _}, conn), do: refuse(conn, :journal_unavailable)
  defp reply({:error, code}, conn), do: refuse(conn, code)

  # The answer to a governed write says only that it is recorded. Its stage says the rest.
  defp submission_status(%{governed: "write"}), do: 202
  defp submission_status(%{outcome_code: code}), do: outcome_status(code)

  defp outcome_status(code) when code in [nil, "ok"], do: 202
  defp outcome_status("invalid_input"), do: 400
  defp outcome_status("approval_required"), do: 403
  defp outcome_status(code) when code in ["unavailable", "not_found"], do: 404
  defp outcome_status("limit_exceeded"), do: 429
  defp outcome_status("reader_key_unavailable"), do: 503
  defp outcome_status(_), do: 500

  defp receipt(e) do
    stage = Execution.stage(e.current_state, e.reason, e.native_operation_id)

    %{
      execution_id: e.id,
      deadline: e.deadline,
      journal_sequence: e.journal_sequence,
      steps: [Map.put(stage, :step_id, e.step_id)]
    }
    |> Map.merge(stage)
    |> outcome(e)
  end

  defp outcome(receipt, %{current_state: state})
       when state in ["recorded", "awaiting_approval", "not_submitted"],
       do: receipt

  defp outcome(receipt, e) do
    receipt = Map.put(receipt, :correlation_id, e.id)

    cond do
      not is_nil(e.result) -> Map.put(receipt, :result, e.result)
      e.outcome_code in [nil, "ok"] -> receipt
      true -> Map.put(receipt, :error, %{code: e.outcome_code, retryable: false})
    end
  end

  # What a decision is about says where it belongs, if there is such an execution. Also if the
  # decision itself is malformed, so nothing has looked at the execution yet.
  defp decided_namespace(%{assertion: a}, conn) do
    case Namespace.recorded(a.target, conn.path_params["id"]) do
      {:ok, namespace} -> namespace
      :error -> :unknown
    end
  end

  # The journal gets the evidence and never the names of the projects. `namespace` finds the
  # one of the entry.
  defp refuse(conn, refusal, namespace \\ fn -> :not_checked end)

  defp refuse(conn, %{code: code, evidence: evidence} = refusal, namespace) do
    Admission.refused(conn.assigns.admitted, code, evidence, namespace.())
    answer(conn, code, Map.take(refusal, [:projects, :more, :decision]))
  end

  defp refuse(conn, code, namespace) when is_map_key(@errors, code) do
    Admission.refused(conn.assigns.admitted, code, %{}, namespace.())
    answer(conn, code, %{})
  end

  defp refuse(conn, code, namespace) do
    if code in [:assertion_expired, :reader_key_unavailable],
      do: Admission.refused(conn.assigns.admitted, code, %{}, namespace.())

    AdmissionController.refused(conn, Error.new(code))
  end

  defp answer(conn, code, details) do
    {status, message} = Map.fetch!(@errors, code)
    error = Map.merge(%{code: code, message: message, retryable: false}, details)
    conn |> put_status(status) |> json(%{error: error})
  end
end
