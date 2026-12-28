defmodule Plausible.Stats.Base do
  @moduledoc """
  Entry point functions for building stats queries.
  """

  use Plausible

  import Ecto.Query

  alias Plausible.Stats.{Query, QueryCore, TableDecider, SQL}

  @spec base_event_query(Query.t() | QueryCore.t()) :: Ecto.Query.t()
  def base_event_query(%mod{} = query) when mod in [Query, QueryCore] do
    events_q = query_events(query)

    if TableDecider.events_join_sessions?(query) do
      sessions_q =
        from(
          s in query_sessions(query),
          select: %{session_id: s.session_id},
          where: s.sign == 1,
          group_by: s.session_id
        )

      from(
        e in events_q,
        join: sq in subquery(sessions_q),
        on: e.session_id == sq.session_id
      )
    else
      events_q
    end
  end

  defp query_events(%QueryCore{} = query_core) do
    from(e in "events_v2", where: ^SQL.WhereBuilder.build(:events, query_core))
    |> add_sampling_query_hint(query_core)
  end

  defp query_events(%Query{} = query) do
    from(e in "events_v2",
      where: ^SQL.WhereBuilder.build(:events, query),
      where: ^SQL.WhereBuilder.derived_name_filter(query)
    )
    |> add_sampling_query_hint(query)
  end

  def query_sessions(%QueryCore{} = query_core) do
    from(s in "sessions_v2", where: ^SQL.WhereBuilder.build(:sessions, query_core))
    |> add_sampling_query_hint(query_core)
  end

  def query_sessions(%Query{} = query) do
    from(s in "sessions_v2", where: ^SQL.WhereBuilder.build(:sessions, query))
    |> add_sampling_query_hint(query)
  end

  on_ee do
    defp add_sampling_query_hint(q, %Query{} = query) do
      add_sampling_query_hint(q, Query.to_core(query))
    end

    defp add_sampling_query_hint(q, %QueryCore{} = query_core) do
      Plausible.Stats.Sampling.add_query_hint(q, query_core)
    end
  else
    defp add_sampling_query_hint(q, _), do: q
  end
end
