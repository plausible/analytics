-- Seeds one site with a year of realistic-looking traffic, straight into the
-- raw analytics tables. Run with psql:
--
--   psql -v site_id=1 -v sessions=2000000 -v days=365 -v domain=bench.example.com -f seed.sql
--
-- Cardinalities and skew roughly follow a mid-sized content site: a few
-- hundred pages with a long tail, ~25 sources, ~40 countries, one pageview
-- plus one engagement event per page, and a few custom events with props.

\set ON_ERROR_STOP on
\timing on

SELECT plausible_ensure_partitions((now() - make_interval(days => :days + 31))::date, 2);

-- pick(arr, skew): a random element, earlier elements more likely
CREATE OR REPLACE FUNCTION pg_temp.pick(arr text[], skew float8) RETURNS text
LANGUAGE sql VOLATILE AS $$
  SELECT arr[1 + floor(power(random(), skew) * cardinality(arr))::int]
$$;

CREATE TEMP TABLE bench_sessions AS
WITH base AS (
  SELECT
    g AS n,
    (g::bigint * 2654435761) AS session_id,
    ((g / 3 + 7919)::bigint * 40503) AS user_id,
    date_trunc('second',
      (now() AT TIME ZONE 'UTC')
      - make_interval(secs => power(random(), 0.8) * :days * 86400))::timestamp AS start,
    1 + floor(power(random(), 2.2) * 7)::int AS pageviews,
    pg_temp.pick(ARRAY['', 'Google', 'Google', 'Twitter', 'Facebook', 'Bing', 'Reddit',
      'DuckDuckGo', 'Hacker News', 'LinkedIn', 'GitHub', 'Yandex', 'Ecosia', 'Instagram',
      'YouTube', 'Baidu', 'Brave', 'Startpage', 'Mastodon', 'Newsletter', 'Product Hunt',
      'Qwant', 'Telegram', 'Pinterest', 'Medium'], 1.6) AS referrer_source,
    pg_temp.pick(ARRAY['US', 'DE', 'GB', 'IN', 'FR', 'CA', 'NL', 'BR', 'AU', 'ES', 'IT',
      'PL', 'SE', 'JP', 'CH', 'AT', 'BE', 'DK', 'NO', 'FI', 'IE', 'PT', 'CZ', 'RU', 'UA',
      'TR', 'MX', 'AR', 'ZA', 'NG', 'KR', 'CN', 'SG', 'ID', 'PH', 'VN', 'IL', 'NZ', 'RO', 'GR'], 2.0) AS country_code,
    pg_temp.pick(ARRAY['Chrome', 'Safari', 'Firefox', 'Edge', 'Samsung Internet', 'Opera',
      'Brave', 'Vivaldi', 'DuckDuckGo Privacy Browser', 'UC Browser'], 2.0) AS browser,
    pg_temp.pick(ARRAY['Windows', 'Mac', 'iOS', 'Android', 'GNU/Linux', 'Chrome OS'], 1.5) AS operating_system,
    pg_temp.pick(ARRAY['Desktop', 'Mobile', 'Tablet'], 1.7) AS screen_size,
    pg_temp.pick(ARRAY['/', '/', '/blog', '/pricing', '/docs', '/about', '/features',
      '/blog/postgres-vs-clickhouse', '/blog/privacy-first-analytics', '/docs/getting-started',
      '/signup', '/login', '/contact', '/changelog'], 1.8) AS entry_base,
    random() AS r_utm,
    floor(random() * 900)::int AS city_pick
  FROM generate_series(1, :sessions) AS g
)
SELECT
  b.*,
  CASE WHEN b.r_utm < 0.08 THEN pg_temp.pick(ARRAY['newsletter', 'twitter', 'google', 'partner'], 1.5) ELSE '' END AS utm_source,
  CASE WHEN b.r_utm < 0.08 THEN pg_temp.pick(ARRAY['email', 'social', 'cpc', 'referral'], 1.5) ELSE '' END AS utm_medium,
  CASE WHEN b.r_utm < 0.08 THEN pg_temp.pick(ARRAY['launch', 'black-friday', 'weekly', 'spring-sale', 'webinar'], 1.5) ELSE '' END AS utm_campaign,
  CASE WHEN b.pageviews > 1 THEN floor(random() * 900)::bigint + 5 ELSE 0 END AS duration,
  b.country_code || '-' || (1 + b.city_pick % 9)::text AS subdivision1_code,
  (2600000 + b.city_pick * 37) AS city_geoname_id,
  (CASE b.browser WHEN 'Chrome' THEN '131.0' WHEN 'Safari' THEN '18.1' WHEN 'Firefox' THEN '133.0' ELSE '1.0' END) AS browser_version,
  (CASE b.operating_system WHEN 'Windows' THEN '11' WHEN 'Mac' THEN '15.1' WHEN 'iOS' THEN '18.1' WHEN 'Android' THEN '15' ELSE '' END) AS operating_system_version,
  (CASE b.referrer_source
     WHEN '' THEN 'Direct'
     WHEN 'Google' THEN 'Organic Search' WHEN 'Bing' THEN 'Organic Search'
     WHEN 'DuckDuckGo' THEN 'Organic Search' WHEN 'Yandex' THEN 'Organic Search'
     WHEN 'Ecosia' THEN 'Organic Search' WHEN 'Baidu' THEN 'Organic Search'
     WHEN 'Brave' THEN 'Organic Search' WHEN 'Startpage' THEN 'Organic Search'
     WHEN 'Qwant' THEN 'Organic Search'
     WHEN 'Newsletter' THEN 'Email'
     WHEN 'Twitter' THEN 'Organic Social' WHEN 'Facebook' THEN 'Organic Social'
     WHEN 'Reddit' THEN 'Organic Social' WHEN 'LinkedIn' THEN 'Organic Social'
     WHEN 'Instagram' THEN 'Organic Social' WHEN 'Mastodon' THEN 'Organic Social'
     WHEN 'Pinterest' THEN 'Organic Social' WHEN 'Telegram' THEN 'Organic Social'
     WHEN 'YouTube' THEN 'Organic Video'
     ELSE 'Referral' END) AS acquisition_channel
FROM base b;

-- One pageview + one engagement event per page in the session, and a
-- "Signup" custom event with props for ~4% of sessions.
CREATE TEMP TABLE bench_events AS
SELECT
  
  s.start + make_interval(secs => (CASE WHEN s.pageviews > 1 THEN s.duration * (i - 1) / (s.pageviews - 1) ELSE 0 END)) AS timestamp,
  i,
  CASE WHEN i = 1 THEN s.entry_base
       ELSE pg_temp.pick(ARRAY['/', '/blog', '/pricing', '/docs', '/about', '/features',
         '/signup', '/login', '/contact', '/changelog', '/docs/api', '/docs/self-hosting',
         '/docs/goals', '/docs/funnels', '/docs/props', '/blog/postgres-vs-clickhouse',
         '/blog/privacy-first-analytics'], 1.5) || CASE WHEN random() < 0.3 THEN '/' || floor(power(random(), 2) * 400)::int ELSE '' END
  END AS pathname,
  s.*
FROM bench_sessions s, generate_series(1, s.pageviews) AS i;

CREATE INDEX ON bench_events (session_id, i);
ANALYZE bench_events;

-- Store "no props" the way the app does: NULL where the schema allows it
-- (after the null_empty_props migration), '{}' otherwise.
SELECT CASE WHEN attnotnull THEN '''{}''' ELSE 'NULL' END AS no_props
FROM pg_attribute
WHERE attrelid = 'events_v2_raw'::regclass AND attname = 'meta.key' \gset

INSERT INTO events_v2_raw (
  site_id, timestamp, user_id, session_id, name, hostname, pathname, referrer,
  referrer_source, utm_medium, utm_source, utm_campaign, country_code,
  subdivision1_code, city_geoname_id, screen_size, operating_system,
  operating_system_version, browser, browser_version, acquisition_channel,
  engagement_time, scroll_depth, "meta.key", "meta.value")
SELECT :site_id, e.timestamp, e.user_id, e.session_id, n.name, :'domain', e.pathname,
  CASE WHEN e.i = 1 AND e.referrer_source <> '' THEN 'https://' || lower(replace(e.referrer_source, ' ', '')) || '.com/' ELSE '' END,
  CASE WHEN e.i = 1 THEN e.referrer_source ELSE e.referrer_source END,
  e.utm_medium, e.utm_source, e.utm_campaign, e.country_code,
  e.subdivision1_code, e.city_geoname_id, e.screen_size, e.operating_system,
  e.operating_system_version, e.browser, e.browser_version, e.acquisition_channel,
  CASE WHEN n.name = 'engagement' THEN 1000 + floor(random() * 120000)::bigint ELSE 0 END,
  CASE WHEN n.name = 'engagement' THEN floor(random() * 101)::smallint ELSE 0 END,
  CASE WHEN n.name = 'Signup' THEN ARRAY['plan', 'method'] ELSE :no_props END,
  CASE WHEN n.name = 'Signup' THEN ARRAY[pg_temp.pick(ARRAY['free', 'pro', 'business'], 1.5), pg_temp.pick(ARRAY['email', 'google', 'github'], 1.5)] ELSE :no_props END
FROM bench_events e
CROSS JOIN LATERAL (
  SELECT 'pageview' AS name
  UNION ALL SELECT 'engagement'
  UNION ALL SELECT 'Signup' WHERE e.i = e.pageviews AND e.n % 25 = 0
) n
ORDER BY e.timestamp;

INSERT INTO sessions_v2_raw (
  site_id, session_id, start, timestamp, user_id, duration, pageviews, events,
  city_geoname_id, sign, is_bounce, hostname, entry_page, exit_page,
  exit_page_hostname, referrer, referrer_source, utm_medium, utm_source,
  utm_campaign, country_code, subdivision1_code, screen_size,
  operating_system, operating_system_version, browser, browser_version,
  acquisition_channel)
SELECT :site_id, s.session_id, s.start, s.start + make_interval(secs => s.duration), s.user_id,
  s.duration, s.pageviews, s.pageviews * 2 + (CASE WHEN s.n % 25 = 0 THEN 1 ELSE 0 END),
  s.city_geoname_id, 1, (s.pageviews = 1)::int, :'domain', s.entry_base, x.pathname, :'domain',
  CASE WHEN s.referrer_source <> '' THEN 'https://' || lower(replace(s.referrer_source, ' ', '')) || '.com/' ELSE '' END,
  s.referrer_source, s.utm_medium, s.utm_source, s.utm_campaign, s.country_code,
  s.subdivision1_code, s.screen_size, s.operating_system, s.operating_system_version,
  s.browser, s.browser_version, s.acquisition_channel
FROM bench_sessions s
JOIN bench_events x ON x.session_id = s.session_id AND x.i = s.pageviews
ORDER BY s.start;

UPDATE sites
SET public = true,
    native_stats_start_at = (now() AT TIME ZONE 'UTC') - make_interval(days => :days + 1),
    stats_start_date = ((now() AT TIME ZONE 'UTC') - make_interval(days => :days + 1))::date
WHERE id = :site_id;

ANALYZE events_v2_raw;
ANALYZE sessions_v2_raw;

SELECT (SELECT count(*) FROM events_v2_raw WHERE site_id = :site_id) AS events,
       (SELECT count(*) FROM sessions_v2_raw WHERE site_id = :site_id) AS sessions;
