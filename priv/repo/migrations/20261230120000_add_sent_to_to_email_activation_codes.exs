defmodule Plausible.Repo.Migrations.AddSentToToEmailActivationCodes do
  use Ecto.Migration

  def change do
    alter table(:email_activation_codes) do
      add :sent_to, :citext
    end
  end
end
