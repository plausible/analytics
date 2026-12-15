-- Stats queries use the `any_value` aggregate, which Postgres has since
-- version 16. On older servers (e.g. Postgres 15 on a managed host) this
-- defines an equivalent one: any non-NULL value of the group.
-- Statements are separated by marker lines.

-- statement
DO $$
BEGIN
  IF current_setting('server_version_num')::int < 160000
     AND NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'any_value' AND prokind = 'a') THEN
    CREATE FUNCTION plausible_any_value_step(anyelement, anyelement)
      RETURNS anyelement LANGUAGE sql IMMUTABLE PARALLEL SAFE
      AS 'SELECT COALESCE($1, $2)';

    CREATE AGGREGATE any_value(anyelement) (
      SFUNC = plausible_any_value_step,
      STYPE = anyelement,
      COMBINEFUNC = plausible_any_value_step,
      PARALLEL = SAFE
    );
  END IF;
END
$$
