defmodule ExOS.Schema do
  @moduledoc """
  The schema defaults for exOS tables: a UUIDv7 `id` primary key generated before
  insert and UUIDv7 foreign keys, both stored as TEXT.

      defmodule ExOS.Policy.Revision do
        use ExOS.Schema

        schema "policy_revisions" do
          field :number, :integer
          belongs_to :policy, ExOS.Policy
        end
      end

  Tables use Ecto's snake_case plural names and `<assoc>_id` foreign keys. Natural
  identifiers (certificate fingerprints, provider IDs, key IDs, revision numbers,
  checkpoint sequences) are unique indexes, not primary keys. The exceptions are
  `journal_entries`, keyed by the gap-free integer `sequence` the single writer
  assigns, and `assertion_uses`, keyed by `(gateway, assertion_id)`.
  """

  defmacro __using__(_opts) do
    quote do
      use Ecto.Schema

      @primary_key {:id, ExOS.UUIDv7, autogenerate: true}
      @foreign_key_type ExOS.UUIDv7
    end
  end
end
