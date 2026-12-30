defmodule ExOS.Journal.Entry do
  @moduledoc """
  One append-only journal entry.

  `metadata` is stored as canonical JSON text, so the chain hash is computed over the
  same bytes that are stored. Metadata never holds request or response content.
  `namespace` counts only together with `target` (`ExOS.Journal.Namespace`).
  """

  use Ecto.Schema

  @primary_key {:sequence, :integer, autogenerate: false}
  schema "journal_entries" do
    field(:recorded_at, :integer)
    field(:kind, :string)
    field(:target, :string)
    field(:namespace, :string)
    field(:principal, :string)
    field(:gateway, :string)
    field(:metadata, :string)
    field(:content_sha256, :string)
    field(:previous_hash, :string)
    field(:entry_hash, :string)
  end

  @type t :: %__MODULE__{}
end
