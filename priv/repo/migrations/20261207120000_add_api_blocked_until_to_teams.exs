defmodule Plausible.Repo.Migrations.AddApiBlockedUntilToTeams do
  use Ecto.Migration

  def change do
    alter table(:teams) do
      add :api_blocked_until, :date
    end
  end
end
