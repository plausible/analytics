defmodule Plausible.Repo.Migrations.ChangeEnterprisePlansUniqueConstraint do
  use Ecto.Migration

  def change do
    alter table(:enterprise_plans) do
      modify :paddle_plan_id, :string, null: true
    end
  end
end
