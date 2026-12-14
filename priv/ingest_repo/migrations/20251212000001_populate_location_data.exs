defmodule Plausible.IngestRepo.Migrations.PopulateLocationData do
  use Ecto.Migration

  def up do
    try do
      Location.load_all()
    rescue
      # Already loaded
      ArgumentError -> nil
    end

    execute(fn -> Plausible.DataMigration.LocationsSync.run() end)
  end

  def down, do: :ok
end
