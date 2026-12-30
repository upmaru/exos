defmodule ExOS.Normals.Normal do
  @moduledoc """
  Projection of one revision of an approved normal (`ExOS.Normals`).

  `gateway` and `principal` name the agent for which it holds, `owner_gateway` and
  `owner_principal` who set it. `set_sequence` is the entry that set it, which can have left
  the journal, and `ended_sequence` the one that replaced or withdrew it.
  """
  use ExOS.Schema
  use Eventful.Transitable
  import Ecto.Changeset

  __MODULE__.ApprovedNormals
  |> governs(:current_state, on: __MODULE__.Event, lock: :lock_version)

  schema "approved_normals" do
    field :current_state, :string, default: "active"
    field :lock_version, :integer, default: 1
    field :gateway, :string
    field :principal, :string
    field :target, :string
    field :namespace, :string
    field :operation, :string
    field :revision, :integer
    field :instance, :map
    field :namespace_total, :map
    field :digest, :string
    field :owner_gateway, :string
    field :owner_principal, :string
    field :set_sequence, :integer
    field :ended_sequence, :integer
  end

  @type t :: %__MODULE__{}

  @doc """
  The transition of the active revision that a journal entry stands for. An entry that sets a
  normal replaces the one before.
  """
  @spec event(String.t(), map()) :: String.t()
  def event("normal", %{"event" => "set"}), do: "replace"
  def event("normal", %{"event" => "withdrawn"}), do: "withdraw"
end
