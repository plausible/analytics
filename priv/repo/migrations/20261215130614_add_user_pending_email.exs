defmodule Plausible.Repo.Migrations.AddUserPendingEmail do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :pending_email, :citext
    end
  end
end
