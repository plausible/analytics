-- Empty custom property arrays are stored as NULL instead of '{}'.
--
-- Most events and sessions carry no custom properties, and an empty array
-- still takes ~13 bytes per column on disk: ~26 of the ~225 bytes of an
-- average event row. NULL takes one bit. The views turn NULL back into '{}',
-- so every query sees exactly the same values as before. Existing rows are
-- left as they are (no table rewrite).
-- Statements are separated by marker lines (see the migration).

-- statement
ALTER TABLE events_v2_raw
  ALTER COLUMN "meta.key" DROP NOT NULL,
  ALTER COLUMN "meta.key" DROP DEFAULT,
  ALTER COLUMN "meta.value" DROP NOT NULL,
  ALTER COLUMN "meta.value" DROP DEFAULT

-- statement
ALTER TABLE sessions_v2_raw
  ALTER COLUMN "entry_meta.key" DROP NOT NULL,
  ALTER COLUMN "entry_meta.key" DROP DEFAULT,
  ALTER COLUMN "entry_meta.value" DROP NOT NULL,
  ALTER COLUMN "entry_meta.value" DROP DEFAULT

-- statement
-- Same views as in 0001 (same columns, names and order), with the array
-- columns wrapped in COALESCE.
DO $outer$
DECLARE
  cols text;
BEGIN
  SELECT string_agg(
           CASE WHEN a.attname IN ('meta.key', 'meta.value')
                THEN format('COALESCE(e.%I, %L::text[] COLLATE plausible_bytes) AS %I', a.attname, '{}', a.attname)
                ELSE format('e.%I', a.attname) END,
           ', ' ORDER BY a.attnum)
    INTO cols
    FROM pg_attribute a
   WHERE a.attrelid = 'events_v2_raw'::regclass AND a.attnum > 0 AND NOT a.attisdropped;

  EXECUTE format($view$
    CREATE OR REPLACE VIEW events_v2 AS
    SELECT
        %s,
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
  $view$, cols);

  SELECT string_agg(
           CASE WHEN a.attname IN ('entry_meta.key', 'entry_meta.value')
                THEN format('COALESCE(s.%I, %L::text[] COLLATE plausible_bytes) AS %I', a.attname, '{}', a.attname)
                ELSE format('s.%I', a.attname) END,
           ', ' ORDER BY a.attnum)
    INTO cols
    FROM pg_attribute a
   WHERE a.attrelid = 'sessions_v2_raw'::regclass AND a.attnum > 0 AND NOT a.attisdropped;

  EXECUTE format($view$
    CREATE OR REPLACE VIEW sessions_v2 AS
    SELECT
        %s,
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
  $view$, cols);
END $outer$
