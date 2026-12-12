defmodule ExOS.Repo.Migrations.TrackExecutionStage do
  use Ecto.Migration

  def change do
    alter table(:executions) do
      add :stage, :text, null: false, default: "recorded"
    end
  end
end
