defmodule ExOS.Journal.AssertionUse do
  @moduledoc """
  The persistent replay window: one row per admitted `(gateway, assertion ID)`, kept
  until the assertion's deadline plus the clock skew has passed.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "assertion_uses" do
    field(:gateway, :string, primary_key: true)
    field(:assertion_id, :string, primary_key: true)
    field(:expires_at, :integer)
    field(:journal_sequence, :integer)
    field(:delivered, :integer, default: 0)
  end

  @doc false
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:gateway, :assertion_id, :expires_at, :journal_sequence])
    |> validate_required([:gateway, :assertion_id, :expires_at, :journal_sequence])
  end
end
