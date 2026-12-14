defmodule Plausible.MigrationUtils do
  @moduledoc """
  Helpers for the analytics (`Plausible.IngestRepo`) migrations.
  """

  use Plausible

  @doc """
  Reads `priv/ingest_repo/sql/<file>` and splits it into single statements on
  lines that read exactly `-- statement`.
  """
  def sql_statements(file) do
    :plausible
    |> Application.app_dir("priv/ingest_repo/sql/#{file}")
    |> File.read!()
    |> String.split(~r/^-- statement$/m)
    |> Enum.drop(1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def enterprise_edition?(), do: ee?()

  def community_edition?(), do: ce?()
end
