defmodule Plausible.Repo.Migrations.AddLastUsedAtToApiKeys do
  use Ecto.Migration

  def change do
    alter table(:api_keys) do
      add :last_used_at, :naive_datetime
    end
  end
end
