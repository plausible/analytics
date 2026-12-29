defmodule Plausible.PendingStatsDeletions do
  @moduledoc """
  Context for pending stats deletions
  """

  import Ecto.Query

  alias Plausible.PendingStatsDeletion
  alias Plausible.Repo
  alias Plausible.Site

  @spec store(Site.t(), atom()) :: {:ok, PendingStatsDeletion.t()}
  def store(%Site{} = site, reason \\ :user_request) do
    Repo.insert(%PendingStatsDeletion{site_id: site.id, reason: reason})
  end

  # ClickHouse rejects query parameters larger than 128kb,
  # and the URL-encoded list of site ids must fit in one.
  @batch_size 10_000

  @spec batch_size() :: pos_integer()
  def batch_size(), do: @batch_size

  @doc """
  Pending deletions to process in a single run
  """
  @spec batch(pos_integer()) :: [pos_integer()]
  def batch(size \\ @batch_size) do
    from(p in PendingStatsDeletion,
      distinct: true,
      order_by: p.site_id,
      limit: ^size,
      select: p.site_id
    )
    |> Repo.all()
  end

  @doc """
  Clears pending deletion records for the given site_ids
  """
  @spec clear([pos_integer()]) :: {non_neg_integer(), nil}
  def clear([]), do: {0, nil}

  def clear(site_ids) do
    Repo.delete_all(from(p in PendingStatsDeletion, where: p.site_id in ^site_ids))
  end
end
