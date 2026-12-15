-- Rewrites of compat functions from 0002 so that Postgres can inline them.
--
-- A `LANGUAGE sql` function is only inlined into the calling query when its
-- body has no sub-SELECT. Otherwise it is called as a function for every row:
-- `to_timezone()` with its alias lookup cost ~20 us per row, which made a
-- monthly time series over a year of sessions take ~10 s instead of ~0.3 s.
--
-- The time zone aliases are now a constant (built from timezone_aliases), and
-- substring search uses one regular expression built from the needles. Once
-- inlined, the work that depends only on constants is done once at planning
-- or on first use instead of per row.
-- Statements are separated by marker lines (see the migration).

-- statement
DO $outer$
DECLARE
  aliases text;
BEGIN
  SELECT COALESCE(jsonb_object_agg(alias, canonical), '{}'::jsonb)::text INTO aliases
  FROM timezone_aliases;

  EXECUTE format(
    'CREATE OR REPLACE FUNCTION to_timezone(ts timestamp, tz text) RETURNS timestamp '
    'LANGUAGE sql STABLE PARALLEL SAFE AS %L',
    format('SELECT ($1 AT TIME ZONE %L) AT TIME ZONE COALESCE(%L::jsonb ->> $2, $2)', 'UTC', aliases));

  EXECUTE format(
    'CREATE OR REPLACE FUNCTION from_timezone(ts timestamp, tz text) RETURNS timestamp '
    'LANGUAGE sql STABLE PARALLEL SAFE AS %L',
    format('SELECT ($1 AT TIME ZONE COALESCE(%L::jsonb ->> $2, $2)) AT TIME ZONE %L', aliases, 'UTC'));
END $outer$

-- statement
-- LIKE patterns '%needle%' for each needle (with %, _ and \ escaped), built
-- with plain string functions so that callers stay inlinable.
CREATE OR REPLACE FUNCTION plausible_substring_patterns(needles text[], lowercase boolean) RETURNS text[]
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT string_to_array(
    '%' || replace(
      replace(replace(replace(
        CASE WHEN $2 THEN lower(array_to_string($1, E'\x01', '')) ELSE array_to_string($1, E'\x01', '') END,
        '\', '\\'), '%', '\%'), '_', '\_'),
      E'\x01', E'%\x01%') || '%',
    E'\x01')
$$

-- statement
-- ClickHouse `multiSearchAny(haystack, needles)`: any needle is a substring.
CREATE OR REPLACE FUNCTION multisearchany(haystack text, needles text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE WHEN COALESCE(cardinality($2), 0) = 0 THEN false
              ELSE COALESCE($1 LIKE ANY (plausible_substring_patterns($2, false)), false) END
$$

-- statement
CREATE OR REPLACE FUNCTION multisearchanycaseinsensitive(haystack text, needles text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT CASE WHEN COALESCE(cardinality($2), 0) = 0 THEN false
              ELSE COALESCE(lower($1) LIKE ANY (plausible_substring_patterns($2, true)), false) END
$$
