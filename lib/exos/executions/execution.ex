defmodule ExOS.Executions.Execution do
  @moduledoc "Durable metadata for a single dispatch. Payloads never enter the receipt."
  use ExOS.Schema
  use Eventful.Transitable
  import Ecto.Changeset

  __MODULE__.Executions |> governs(:current_state, on: __MODULE__.Event, lock: :lock_version)

  schema "executions" do
    field :gateway, :string
    field :principal, :string
    field :target, :string
    field :dispatch_id, :string
    field :request_sha256, :string
    field :step_id, :string
    field :operation_id, :string
    field :contract_version, :string
    field :deadline, :integer
    field :current_state, :string, default: "recorded"
    field :lock_version, :integer, default: 1
    field :outcome_code, :string
    field :reason, :string
    field :governed, :string
    field :result, :map, virtual: true
    field :journal_sequence, :integer
  end

  # Why a step never started. A submitter gets no more precise cause than this.
  @reasons ~w(approval_denied expired not_permitted plan_refused provider_refused provider_unavailable limit_exceeded refusal_limit restarted)

  @doc "The states of an execution that nothing has started yet."
  defguard is_unstarted(state) when state in ["recorded", "awaiting_approval"]

  @doc """
  Whether the deployment policy named the caller, and no entry of the host did. Decided
  when the execution was recorded, so it still holds if the operation goes away.
  """
  @spec governed?(%__MODULE__{}) :: boolean()
  def governed?(%__MODULE__{governed: kind}), do: kind != nil

  @doc """
  The transition that a journal entry stands for. The live path, replay and the event feed
  all use this, so an entry has one meaning.
  """
  @spec event(String.t(), map()) :: String.t()
  def event("approval_requested", _), do: "await"
  def event("capability_intent", _), do: "dispatch"
  def event("capability_denied", _), do: "refuse"
  def event("execution_not_submitted", %{"reason" => _}), do: "withhold"
  def event("execution_not_submitted", _), do: "expire"
  def event("capability_outcome", %{"submitted" => false}), do: "void"
  def event("capability_outcome", %{"code" => "ok"}), do: "succeed"
  def event("capability_outcome", %{"code" => "revoked"}), do: "revoke"
  def event("capability_outcome", %{"code" => "indeterminate"}), do: "lose"
  def event("capability_outcome", %{"code" => _}), do: "fail"

  @doc "Why an execution that this entry ends as `not_submitted` never started, or `nil`."
  @spec reason(String.t(), map()) :: String.t() | nil
  def reason(kind, metadata) do
    case {event(kind, metadata), metadata} do
      {"expire", _} -> "expired"
      {event, %{"reason" => reason}} when event in ["withhold", "void"] -> known!(reason)
      _ -> nil
    end
  end

  defp known!(reason) when reason in @reasons, do: reason

  @doc "The stage as every answer and event shows it. Only `not_submitted` has a reason."
  @spec stage(String.t(), String.t() | nil) :: map()
  def stage("not_submitted", reason) when is_binary(reason),
    do: %{stage: "not_submitted", reason: reason}

  def stage(state, nil), do: %{stage: state}
end
