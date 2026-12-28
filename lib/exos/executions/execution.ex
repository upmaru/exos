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
    field :result, :map, virtual: true
    field :journal_sequence, :integer
  end

  @doc """
  Whether the operation belongs to a provider. The IDs of ExOS core have a dot and those of
  providers have none.
  """
  @spec governed?(%{operation_id: String.t()}) :: boolean()
  def governed?(%{operation_id: id}), do: not String.contains?(id, ".")

  @doc """
  The transition that a journal entry stands for. The live path, replay and the event feed
  all use this, so an entry has one meaning.
  """
  @spec event(String.t(), map()) :: String.t()
  def event("capability_intent", _), do: "dispatch"
  def event("capability_denied", _), do: "refuse"
  def event("execution_not_submitted", _), do: "expire"
  def event("capability_outcome", %{"code" => "ok"}), do: "succeed"
  def event("capability_outcome", %{"code" => "revoked"}), do: "revoke"
  def event("capability_outcome", %{"code" => "indeterminate"}), do: "lose"
  def event("capability_outcome", %{"code" => _}), do: "fail"
end
