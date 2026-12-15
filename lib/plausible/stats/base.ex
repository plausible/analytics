defmodule Plausible.Stats.Base do
  use Plausible

  alias Plausible.Stats.{TableDecider, SQL}
  import Ecto.Query

  def base_event_query(query) do
    events_q = query_events(query)

    if TableDecider.events_join_sessions?(query) do
      # A semi-join (`IN`) rather than a join on the grouped session ids:
      # Postgres can then hash the sessions once for all parallel workers.
      sessions_q =
        from(
          s in query_sessions(query),
          select: s.session_id,
          where: s.sign == 1
        )

      from(e in events_q, where: e.session_id in subquery(sessions_q))
    else
      events_q
    end
  end

  defp query_events(query) do
    q = from(e in "events_v2", where: ^SQL.WhereBuilder.build(:events, query))

    on_ee do
      q = Plausible.Stats.Sampling.add_query_hint(q, query)
    end

    q
  end

  def query_sessions(query) do
    q = from(s in "sessions_v2", where: ^SQL.WhereBuilder.build(:sessions, query))

    on_ee do
      q = Plausible.Stats.Sampling.add_query_hint(q, query)
    end

    q
  end
end
