defmodule ExOS.Repo.Migrations.TrackContextDelivery do
  use Ecto.Migration

  def change do
    alter table(:assertion_uses) do
      add :delivered, :integer, null: false, default: 0
    end
  end
end
