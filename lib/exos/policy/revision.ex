defmodule ExOS.Policy.Revision do
  @moduledoc """
  One activated policy document with the exact bytes and signature it arrived with.

  The highest revision of a kind in the open installation is the active one, so
  activation is a single insert. Earlier rows are the policy history and the memory
  of which revision numbers are used.
  """
  use ExOS.Schema

  schema "policy_revisions" do
    field :installation_id, ExOS.UUIDv7

    field :kind, Ecto.Enum, values: [:baseline, :owner_grants, :central, :standalone]

    field :issuer, :string
    field :target, :string
    field :generation, :integer
    field :revision, :integer
    field :digest, :string
    field :expires_at, :integer
    field :document, :string
    field :key_id, :string
    field :signature, :string
    field :activated_at, :integer
  end

  @type t :: %__MODULE__{}
end
