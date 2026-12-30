defmodule ExOS.Executions.Decision do
  @moduledoc """
  An approver's answer to a governed write that waits, from a gateway.

  `decide/4` applies the cases of `POST /executions/{id}/approvals` in their order, inside
  one write of the journal writer. Only the last one records a decision. Everybody who may
  not decide gets the same refusal, and the journal has the case.
  """

  alias ExOS.Capability.{Approval, Approvals, Governance}
  alias ExOS.Executions.{Execution, Unsent}
  alias ExOS.{Journal, Repo, UUIDv7}
  alias ExOS.Journal.{Content, Entry, Projection}

  @enforce_keys [:step_id, :plan_sha256, :decision]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          step_id: String.t(),
          plan_sha256: String.t(),
          decision: :approve | :deny
        }

  @typedoc "`evidence` is for the journal, and `decision` for the caller."
  @type refusal :: %{
          required(:code) =>
            :approval_refused
            | :plan_mismatch
            | :already_decided
            | :approval_closed
            | :plan_not_allowed,
          required(:evidence) => map(),
          optional(:decision) => :approve | :deny
        }

  @decisions %{"approve" => :approve, "deny" => :deny}

  @spec parse(term()) :: {:ok, t()} | {:error, :invalid_decision}
  def parse(%{"step_id" => step, "plan_sha256" => plan, "decision" => decision} = body)
      when map_size(body) == 3 and is_binary(step) and is_binary(plan) and
             is_map_key(@decisions, decision) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, plan),
      do: {:ok, %__MODULE__{step_id: step, plan_sha256: plan, decision: @decisions[decision]}},
      else: {:error, :invalid_decision}
  end

  def parse(_), do: {:error, :invalid_decision}

  @doc """
  Decides on the execution `id` as the signed caller `a`. `plan` is what the request asks
  about, from the process that waits, or `nil` if there is no such process. A write that
  waits without one can never run, so this ends it.
  """
  @spec decide(map(), String.t(), t(), map() | nil) ::
          {:ok, :approve | :deny} | {:error, atom() | refusal()}
  def decide(a, id, %__MODULE__{} = decision, plan) do
    run = fn content ->
      Journal.Writer.run(fn -> settle(a, find(id), decision, {plan, content}) end)
    end

    # Only a decision that is recorded needs the reader key.
    result =
      with {:error, :reader_key_unavailable} = missing <- sealed(plan, run), do: run.(missing)

    with {:ok, answer} <- result, do: answer
  end

  defp sealed(nil, run), do: run.(nil)
  defp sealed(plan, run), do: plan |> Approvals.shown() |> Content.with_sealed(run)

  defp find(id) do
    with {:ok, ^id} <- UUIDv7.cast(id),
         %Execution{governed: "write"} = execution <- Projection.checked(Execution, id) do
      approval = Projection.checked(Approval, id)
      %{execution: execution, approval: approval, request: approval && request(approval)}
    else
      _ -> nil
    end
  end

  defp request(approval), do: Repo.get!(Entry, approval.request_sequence)

  # `{:ok, answer}` commits what the answer needed, which is nothing for most of them.
  defp settle(a, found, decision, source) do
    now = System.os_time(:millisecond)

    cond do
      a.deadline <= now -> {:error, :assertion_expired}
      repeated?(a, found, decision) -> {:ok, {:ok, decision.decision}}
      cause = not_permitted(a, found) -> refuse(:approval_refused, %{"refused_because" => cause})
      not same_plan?(found, decision) -> refuse(:plan_mismatch)
      found.approval.decision_sequence -> already_decided(found.approval)
      true -> first(a, found, decision, source, now)
    end
  end

  # Needs no key and no policy, so it also works after the expiry and after a restart.
  defp repeated?(a, %{approval: %Approval{decision_sequence: decided} = approval} = found, d)
       when is_integer(decided) do
    "approvals.decide" in a.scopes and found.execution.target == a.target and
      approval.approver_gateway == a.gateway and approval.approver_principal == a.principal and
      same_plan?(found, d) and recorded(approval) == d.decision
  end

  defp repeated?(_, _, _), do: false

  defp same_plan?(%{execution: execution, approval: approval}, decision) do
    decision.step_id == execution.step_id and decision.plan_sha256 == approval.plan_sha256
  end

  defp recorded(approval) do
    %{"decision" => decision} = Journal.metadata(Repo.get!(Entry, approval.decision_sequence))
    Map.fetch!(@decisions, decision)
  end

  defp not_permitted(a, found) do
    cond do
      "approvals.decide" not in a.scopes -> "scope_missing"
      is_nil(found) or elsewhere?(a, found.execution) -> "execution_unknown"
      is_nil(found.approval) -> "never_requested"
      found.execution.principal == a.principal -> "requester"
      Governance.decides?(Governance.approver(a), found.request) -> nil
      true -> "approver_not_named"
    end
  end

  defp elsewhere?(a, execution),
    do: execution.gateway != a.gateway or execution.target != a.target

  defp already_decided(approval) do
    {:error, refusal} = refusal(:already_decided)
    {:ok, {:error, Map.put(refusal, :decision, recorded(approval))}}
  end

  defp first(a, %{execution: execution, approval: approval}, decision, {plan, content}, now) do
    {:ok, latest} = Journal.latest_recorded_at()

    cond do
      execution.current_state != "awaiting_approval" -> refuse(:approval_closed)
      max(now, latest) >= approval.expires_at -> close(execution, "expired", now)
      now < latest -> {:error, :clock_unreliable}
      is_nil(plan) -> close(execution, "restarted", now)
      true -> decide_open(a, {execution, approval}, decision, {plan, content}, now)
    end
  end

  defp decide_open(a, {execution, approval}, %{decision: choice}, {plan, content}, now) do
    with {:ok, descriptor} <- Approvals.held(plan, approval),
         resolved = Governance.reviewed(descriptor, plan),
         {:ok, evidence} <- Governance.decide(descriptor, resolved, a, approval, {choice, now}),
         %Content{} <- content,
         {:ok, ^choice} <-
           Approvals.record(a, approval, descriptor, {choice, evidence, content}, now) do
      {:ok, {:ok, choice}}
    else
      # The operation went away or is another one now.
      :error ->
        close(execution, "not_permitted", now)

      {:error, {:policy, _, %{"policy_reason" => reason}}}
      when reason in ["policy_unavailable", "policy_host_unknown"] ->
        unreadable()

      {:error, {:policy, _, evidence}} ->
        disallowed(execution, evidence, now)

      {:error, _} = error ->
        error
    end
  end

  defp unreadable, do: {:error, :journal_unavailable}

  defp disallowed(execution, evidence, now) do
    with {:ok, _} <- Unsent.finish(execution, "not_permitted", now),
         do: refuse(:plan_not_allowed, evidence)
  end

  defp close(execution, reason, now) do
    with {:ok, _} <- Unsent.finish(execution, reason, now), do: refuse(:approval_closed)
  end

  defp refuse(code, evidence \\ %{}), do: {:ok, refusal(code, evidence)}
  defp refusal(code, evidence \\ %{}), do: {:error, %{code: code, evidence: evidence}}
end
