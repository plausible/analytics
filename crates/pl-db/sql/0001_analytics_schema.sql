-- Analytics storage on Postgres, replacing Plausible CE's ClickHouse tables.
--
-- Each ClickHouse table becomes a Postgres table (or a partitioned table plus a
-- view where ClickHouse had ALIAS columns). Names and columns match upstream so
-- the Ecto code keeps working with minimal changes:
--
--   events_v2   = view over events_v2_raw   (monthly partitions on timestamp)
--   sessions_v2 = view over sessions_v2_raw (monthly partitions on start)
--
-- Statements are separated by marker lines (see the migration).

-- statement
-- Text in the analytics tables sorts and compares bytewise, like ClickHouse
-- strings (and faster than a linguistic collation). Postgres 17 has a builtin
-- byte-order collation with Unicode-aware lower()/ILIKE; older versions use "C".
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_collation WHERE collname = 'plausible_bytes'
                 AND collnamespace = current_schema()::regnamespace) THEN
    IF EXISTS (SELECT 1 FROM pg_collation WHERE collname = 'pg_c_utf8') THEN
      CREATE COLLATION plausible_bytes FROM pg_c_utf8;
    ELSE
      CREATE COLLATION plausible_bytes FROM "C";
    END IF;
  END IF;
END $$

-- statement
CREATE TABLE IF NOT EXISTS location_data (
    type text NOT NULL,
    id   text NOT NULL,
    name text NOT NULL,
    PRIMARY KEY (type, id)
)

-- statement
CREATE TABLE IF NOT EXISTS location_data_version (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    version text NOT NULL
)

-- statement
-- Equivalent of ClickHouse's dictGet('location_data_dict', 'name', (type, id)).
-- A plain SQL function so the planner can inline it.
CREATE OR REPLACE FUNCTION location_name(loc_type text, loc_id text)
RETURNS text LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT COALESCE((SELECT name FROM location_data
                    WHERE type = loc_type AND id = (loc_id COLLATE "default")), '')
$$

-- statement
CREATE TABLE IF NOT EXISTS events_v2_raw (
    -- fixed width columns first, to avoid alignment padding
    site_id                    bigint      NOT NULL,
    timestamp                  timestamp(0) NOT NULL,
    user_id                    bigint      NOT NULL,
    session_id                 bigint      NOT NULL,
    city_geoname_id            integer     NOT NULL DEFAULT 0,
    engagement_time            bigint      NOT NULL DEFAULT 0,
    scroll_depth               smallint    NOT NULL DEFAULT 0,
    revenue_reporting_amount   numeric(18, 3),
    revenue_source_amount      numeric(18, 3),
    name                       text COLLATE plausible_bytes        NOT NULL,
    hostname                   text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    pathname                   text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    referrer                   text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    referrer_source            text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    click_id_param             text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_medium                 text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_source                 text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_campaign               text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_content                text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_term                   text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    country_code               text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    subdivision1_code          text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    subdivision2_code          text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    screen_size                text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    operating_system           text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    operating_system_version   text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    browser                    text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    browser_version            text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    revenue_reporting_currency text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    revenue_source_currency    text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    acquisition_channel        text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    "meta.key"                 text[] COLLATE plausible_bytes      NOT NULL DEFAULT '{}',
    "meta.value"               text[] COLLATE plausible_bytes      NOT NULL DEFAULT '{}'
) PARTITION BY RANGE (timestamp)

-- statement
-- Almost every stats query is "this site, this time range".
CREATE INDEX IF NOT EXISTS events_v2_raw_site_timestamp ON events_v2_raw (site_id, timestamp)

-- statement
-- Custom event goals, funnels and goal suggestions look events up by name.
CREATE INDEX IF NOT EXISTS events_v2_raw_site_name_timestamp ON events_v2_raw (site_id, name, timestamp)
  WHERE name <> 'pageview' AND name <> 'engagement'

-- statement
CREATE TABLE IF NOT EXISTS events_v2_raw_default PARTITION OF events_v2_raw DEFAULT

-- statement
CREATE OR REPLACE VIEW events_v2 AS
SELECT
    e.*,
    e.city_geoname_id                                      AS city,
    e.country_code                                         AS country,
    e.screen_size                                          AS device,
    e.screen_size                                          AS screen,
    e.operating_system                                     AS os,
    e.operating_system_version                             AS os_version,
    e.subdivision1_code                                    AS region,
    e.referrer_source                                      AS source,
    e.acquisition_channel                                  AS channel,
    location_name('country', e.country_code)               AS country_name,
    location_name('subdivision', e.subdivision1_code)      AS region_name,
    location_name('city', e.city_geoname_id::text)         AS city_name
FROM events_v2_raw e

-- statement
CREATE TABLE IF NOT EXISTS sessions_v2_raw (
    site_id                  bigint      NOT NULL,
    session_id               bigint      NOT NULL,
    start                    timestamp(0) NOT NULL,
    timestamp                timestamp(0) NOT NULL,
    user_id                  bigint      NOT NULL,
    duration                 bigint      NOT NULL DEFAULT 0,
    pageviews                integer     NOT NULL DEFAULT 0,
    events                   integer     NOT NULL DEFAULT 0,
    city_geoname_id          integer     NOT NULL DEFAULT 0,
    sign                     smallint    NOT NULL DEFAULT 1,
    is_bounce                smallint    NOT NULL DEFAULT 0,
    hostname                 text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    entry_page               text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    exit_page                text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    exit_page_hostname       text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    referrer                 text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    referrer_source          text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    click_id_param           text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_medium               text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_source               text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_campaign             text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_content              text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    utm_term                 text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    country_code             text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    subdivision1_code        text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    subdivision2_code        text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    screen_size              text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    operating_system         text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    operating_system_version text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    browser                  text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    browser_version          text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    transferred_from         text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    acquisition_channel      text COLLATE plausible_bytes        NOT NULL DEFAULT '',
    "entry_meta.key"         text[] COLLATE plausible_bytes      NOT NULL DEFAULT '{}',
    "entry_meta.value"       text[] COLLATE plausible_bytes      NOT NULL DEFAULT '{}',
    -- ClickHouse kept every version of a session and collapsed them with `sign`.
    -- Postgres keeps one row per session and updates it in place (upsert).
    PRIMARY KEY (site_id, session_id, start)
) PARTITION BY RANGE (start)

-- statement
CREATE INDEX IF NOT EXISTS sessions_v2_raw_site_start ON sessions_v2_raw (site_id, start)

-- statement
-- Sessions that started before a query range but were still active during it.
CREATE INDEX IF NOT EXISTS sessions_v2_raw_site_timestamp ON sessions_v2_raw (site_id, timestamp)

-- statement
CREATE TABLE IF NOT EXISTS sessions_v2_raw_default PARTITION OF sessions_v2_raw DEFAULT

-- statement
CREATE OR REPLACE VIEW sessions_v2 AS
SELECT
    s.*,
    s.city_geoname_id                                      AS city,
    s.country_code                                         AS country,
    s.screen_size                                          AS device,
    s.screen_size                                          AS screen,
    s.operating_system                                     AS os,
    s.operating_system_version                             AS os_version,
    s.subdivision1_code                                    AS region,
    s.referrer_source                                      AS source,
    s.hostname                                             AS entry_page_hostname,
    s.acquisition_channel                                  AS channel,
    location_name('country', s.country_code)               AS country_name,
    location_name('subdivision', s.subdivision1_code)      AS region_name,
    location_name('city', s.city_geoname_id::text)         AS city_name
FROM sessions_v2_raw s

-- statement
-- Creates monthly partitions of events_v2_raw and sessions_v2_raw from
-- `from_month` up to `months_ahead` months after the current month. Idempotent.
-- A month whose rows already sit in the default partition is skipped (Postgres
-- refuses to create it), so the default partition keeps those rows.
CREATE OR REPLACE FUNCTION plausible_ensure_partitions(from_month date, months_ahead integer)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    m date := date_trunc('month', from_month)::date;
    last_month date := (date_trunc('month', now()) + make_interval(months => months_ahead))::date;
    parent text;
    part text;
    col text;
    has_rows boolean;
BEGIN
    WHILE m <= last_month LOOP
        FOREACH parent IN ARRAY ARRAY['events_v2_raw', 'sessions_v2_raw'] LOOP
            part := parent || '_' || to_char(m, 'YYYY_MM');
            col := CASE parent WHEN 'events_v2_raw' THEN 'timestamp' ELSE 'start' END;

            IF to_regclass(part) IS NULL THEN
                EXECUTE format(
                    'SELECT EXISTS (SELECT 1 FROM %I WHERE %I >= %L AND %I < %L)',
                    parent || '_default', col, m, col, (m + interval '1 month')::date)
                INTO has_rows;

                IF NOT has_rows THEN
                    EXECUTE format(
                        'CREATE TABLE %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)',
                        part, parent, m, (m + interval '1 month')::date);

                    IF parent = 'sessions_v2_raw' THEN
                        -- Sessions are updated in place on every event: leave room
                        -- for HOT updates and vacuum the dead row versions early.
                        EXECUTE format(
                            'ALTER TABLE %I SET (fillfactor = 70, autovacuum_vacuum_scale_factor = 0.02, autovacuum_analyze_scale_factor = 0.02)',
                            part);
                    ELSE
                        -- Append-only: only freeze/analyze matters.
                        EXECUTE format(
                            'ALTER TABLE %I SET (autovacuum_vacuum_insert_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02)',
                            part);
                    END IF;
                END IF;
            END IF;
        END LOOP;

        m := (m + interval '1 month')::date;
    END LOOP;
END $$

-- statement
SELECT plausible_ensure_partitions((now() - interval '1 month')::date, 3)

-- statement
CREATE TABLE IF NOT EXISTS imported_visitors (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    visitors bigint NOT NULL DEFAULT 0, pageviews bigint NOT NULL DEFAULT 0,
    bounces bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_sources (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    source text COLLATE plausible_bytes NOT NULL DEFAULT '', channel text COLLATE plausible_bytes NOT NULL DEFAULT '', referrer text COLLATE plausible_bytes NOT NULL DEFAULT '',
    utm_source text COLLATE plausible_bytes NOT NULL DEFAULT '', utm_medium text COLLATE plausible_bytes NOT NULL DEFAULT '',
    utm_campaign text COLLATE plausible_bytes NOT NULL DEFAULT '', utm_content text COLLATE plausible_bytes NOT NULL DEFAULT '',
    utm_term text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, pageviews bigint NOT NULL DEFAULT 0,
    bounces bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_pages (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    hostname text COLLATE plausible_bytes NOT NULL DEFAULT '', page text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visits bigint NOT NULL DEFAULT 0, visitors bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0, exits bigint NOT NULL DEFAULT 0,
    total_scroll_depth bigint NOT NULL DEFAULT 0, total_scroll_depth_visits bigint NOT NULL DEFAULT 0,
    total_time_on_page bigint NOT NULL DEFAULT 0, total_time_on_page_visits bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_entry_pages (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    entry_page text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, entrances bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_exit_pages (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    exit_page text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, visit_duration bigint NOT NULL DEFAULT 0,
    exits bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_custom_events (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    name text COLLATE plausible_bytes NOT NULL DEFAULT '', link_url text COLLATE plausible_bytes NOT NULL DEFAULT '', path text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, events bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_devices (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    device text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_browsers (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    browser text COLLATE plausible_bytes NOT NULL DEFAULT '', browser_version text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
CREATE TABLE IF NOT EXISTS imported_operating_systems (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    operating_system text COLLATE plausible_bytes NOT NULL DEFAULT '', operating_system_version text COLLATE plausible_bytes NOT NULL DEFAULT '',
    visitors bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
-- Imported tables: written once per import, read by (site_id, date range),
-- deleted by (site_id, import_id). One composite index each covers all three.
DO $$
DECLARE t text; c text;
BEGIN
  FOREACH t IN ARRAY ARRAY['imported_visitors', 'imported_sources', 'imported_pages',
    'imported_entry_pages', 'imported_exit_pages', 'imported_custom_events',
    'imported_devices', 'imported_browsers', 'imported_operating_systems']
  LOOP
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %I (site_id, date, import_id)', t || '_site_date', t);
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %I (site_id, import_id)', t || '_site_import', t);
    -- tables adopted from an older database may lack the default and collation
    EXECUTE format('ALTER TABLE %I ALTER COLUMN import_id SET DEFAULT 0', t);
    FOR c IN SELECT column_name FROM information_schema.columns
             WHERE table_schema = current_schema() AND table_name = t
               AND data_type = 'text' AND collation_name IS DISTINCT FROM 'plausible_bytes'
    LOOP
      EXECUTE format('ALTER TABLE %I ALTER COLUMN %I TYPE text COLLATE plausible_bytes', t, c);
    END LOOP;
  END LOOP;
END $$

-- statement
-- imported_locations has ClickHouse ALIAS columns for location names, so it is
-- a view over imported_locations_raw. A plain imported_locations table (from an
-- earlier version of this fork) is adopted as the raw table.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_class WHERE relname = 'imported_locations' AND relkind = 'r'
             AND relnamespace = current_schema()::regnamespace)
     AND to_regclass('imported_locations_raw') IS NULL THEN
    ALTER TABLE imported_locations RENAME TO imported_locations_raw;
    ALTER INDEX IF EXISTS imported_locations_site_date RENAME TO imported_locations_raw_site_date;
    ALTER INDEX IF EXISTS imported_locations_site_import RENAME TO imported_locations_raw_site_import;
  END IF;
END $$

-- statement
CREATE TABLE IF NOT EXISTS imported_locations_raw (
    site_id bigint NOT NULL, import_id bigint NOT NULL DEFAULT 0, date date NOT NULL,
    country text COLLATE plausible_bytes NOT NULL DEFAULT '', region text COLLATE plausible_bytes NOT NULL DEFAULT '', city bigint NOT NULL DEFAULT 0,
    visitors bigint NOT NULL DEFAULT 0, visits bigint NOT NULL DEFAULT 0,
    visit_duration bigint NOT NULL DEFAULT 0, bounces bigint NOT NULL DEFAULT 0,
    pageviews bigint NOT NULL DEFAULT 0
)

-- statement
ALTER TABLE imported_locations_raw ALTER COLUMN import_id SET DEFAULT 0

-- statement
DO $$
DECLARE c text;
BEGIN
  FOR c IN SELECT column_name FROM information_schema.columns
           WHERE table_schema = current_schema() AND table_name = 'imported_locations_raw'
             AND data_type = 'text' AND collation_name IS DISTINCT FROM 'plausible_bytes'
  LOOP
    EXECUTE format('ALTER TABLE imported_locations_raw ALTER COLUMN %I TYPE text COLLATE plausible_bytes', c);
  END LOOP;
END $$

-- statement
CREATE INDEX IF NOT EXISTS imported_locations_raw_site_date ON imported_locations_raw (site_id, date, import_id)

-- statement
CREATE INDEX IF NOT EXISTS imported_locations_raw_site_import ON imported_locations_raw (site_id, import_id)

-- statement
CREATE OR REPLACE VIEW imported_locations AS
SELECT
    l.*,
    location_name('country', l.country)          AS country_name,
    location_name('subdivision', l.region)       AS region_name,
    location_name('city', l.city::text)          AS city_name
FROM imported_locations_raw l

-- statement
CREATE TABLE IF NOT EXISTS ingest_counters (
    event_timebucket       timestamp(0) NOT NULL,
    site_id                bigint,
    domain                 text        NOT NULL,
    metric                 text        NOT NULL,
    tracker_script_version integer     DEFAULT 0,
    value                  bigint      NOT NULL DEFAULT 0
)

-- statement
CREATE INDEX IF NOT EXISTS ingest_counters_domain_time ON ingest_counters (domain, event_timebucket)

-- statement
CREATE INDEX IF NOT EXISTS ingest_counters_site_time ON ingest_counters (site_id, event_timebucket)
