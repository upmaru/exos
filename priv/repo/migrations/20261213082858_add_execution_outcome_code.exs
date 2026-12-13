defmodule ExOS.Repo.Migrations.AddExecutionOutcomeCode do
  use Ecto.Migration

  def change do
    alter table(:executions) do
      add :outcome_code, :text
    end
  end
end
