defmodule Plausible.ImportDeletionRepo do
  @moduledoc """
  Analytics data access with its own small connection pool, backed by
  Postgres. See `Plausible.AnalyticsRepo`.
  """

  use Plausible.AnalyticsRepo

  defmacro __using__(_) do
    quote do
      alias Plausible.ImportDeletionRepo
      import Ecto
      import Ecto.Query, only: [from: 1, from: 2]
    end
  end

  @impl true
  def prepare_query(_operation, query, opts) do
    {query, Keyword.delete(opts, :settings)}
  end
end
