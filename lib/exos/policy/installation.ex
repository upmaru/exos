defmodule ExOS.Policy.Installation do
  @moduledoc """
  One selection of a policy mode, authority, target and enrollment generation.

  Changing any of them ends the installation, and with it the policy, enrollment
  and approvals that belonged to it. Ended rows stay, so an ended enrollment
  generation cannot come back. `refresh_required` holds an enrolled host's policy,
  across restarts, until the authority confirms the current revision.
  """
  use ExOS.Schema
  use Eventful.Transitable
  import Ecto.Changeset

  __MODULE__.PolicyInstallations
  |> governs(:current_state, on: __MODULE__.Event, lock: :lock_version)

  schema "policy_installations" do
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 1
    field :mode, Ecto.Enum, values: [:baseline, :enrolled, :standalone]
    field :issuer, :string
    field :target, :string
    field :generation, :integer
    field :clock_high_water, :integer
    field :clock_suspect, :integer, default: 0
    field :refresh_required, :integer, default: 0
    field :started_at, :integer
    field :ended_at, :integer
  end

  @type t :: %__MODULE__{}
end
