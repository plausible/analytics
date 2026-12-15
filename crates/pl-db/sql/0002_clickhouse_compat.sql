-- Small SQL functions that mirror the ClickHouse functions upstream's queries
-- use, so most query fragments translate one-to-one. They are plain
-- `LANGUAGE sql` functions, which the planner inlines: no call overhead.
-- Statements are separated by marker lines (see the migration).

-- statement
-- ClickHouse `empty(x)`. ClickHouse fills unmatched join columns with ''
-- where Postgres has NULL, so NULL counts as empty too.
CREATE OR REPLACE FUNCTION empty(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE($1, '') = '' $$

-- statement
CREATE OR REPLACE FUNCTION empty(value anyarray) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE(cardinality($1), 0) = 0 $$

-- statement
CREATE OR REPLACE FUNCTION notempty(value text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE($1, '') <> '' $$

-- statement
CREATE OR REPLACE FUNCTION notempty(value anyarray) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE(cardinality($1), 0) > 0 $$

-- statement
-- ClickHouse `has(array, element)`.
CREATE OR REPLACE FUNCTION has(arr anycompatiblearray, element anycompatible) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE($2 = ANY($1), false) $$

-- statement
-- Old timezone names (e.g. Asia/Calcutta) that some Postgres builds no longer
-- ship (Debian moved them to tzdata-legacy), mapped to their canonical zones.
CREATE TABLE IF NOT EXISTS timezone_aliases (alias text PRIMARY KEY, canonical text NOT NULL)

-- statement
INSERT INTO timezone_aliases (alias, canonical) VALUES
  ('Australia/ACT', 'Australia/Sydney'),
  ('Australia/LHI', 'Australia/Lord_Howe'),
  ('Australia/NSW', 'Australia/Sydney'),
  ('Australia/North', 'Australia/Darwin'),
  ('Australia/Queensland', 'Australia/Brisbane'),
  ('Australia/South', 'Australia/Adelaide'),
  ('Australia/Tasmania', 'Australia/Hobart'),
  ('Australia/Victoria', 'Australia/Melbourne'),
  ('Australia/West', 'Australia/Perth'),
  ('Australia/Yancowinna', 'Australia/Broken_Hill'),
  ('Brazil/Acre', 'America/Rio_Branco'),
  ('Brazil/DeNoronha', 'America/Noronha'),
  ('Brazil/East', 'America/Sao_Paulo'),
  ('Brazil/West', 'America/Manaus'),
  ('Canada/Atlantic', 'America/Halifax'),
  ('Canada/Central', 'America/Winnipeg'),
  ('Canada/Eastern', 'America/Toronto'),
  ('Canada/Mountain', 'America/Edmonton'),
  ('Canada/Newfoundland', 'America/St_Johns'),
  ('Canada/Pacific', 'America/Vancouver'),
  ('Canada/Saskatchewan', 'America/Regina'),
  ('Canada/Yukon', 'America/Whitehorse'),
  ('Chile/Continental', 'America/Santiago'),
  ('Chile/EasterIsland', 'Pacific/Easter'),
  ('Cuba', 'America/Havana'),
  ('Egypt', 'Africa/Cairo'),
  ('Eire', 'Europe/Dublin'),
  ('GB', 'Europe/London'),
  ('GB-Eire', 'Europe/London'),
  ('Hongkong', 'Asia/Hong_Kong'),
  ('Iran', 'Asia/Tehran'),
  ('Israel', 'Asia/Jerusalem'),
  ('Jamaica', 'America/Jamaica'),
  ('Japan', 'Asia/Tokyo'),
  ('Kwajalein', 'Pacific/Kwajalein'),
  ('Libya', 'Africa/Tripoli'),
  ('Mexico/BajaNorte', 'America/Tijuana'),
  ('Mexico/BajaSur', 'America/Mazatlan'),
  ('Mexico/General', 'America/Mexico_City'),
  ('NZ', 'Pacific/Auckland'),
  ('NZ-CHAT', 'Pacific/Chatham'),
  ('Navajo', 'America/Denver'),
  ('PRC', 'Asia/Shanghai'),
  ('Poland', 'Europe/Warsaw'),
  ('Portugal', 'Europe/Lisbon'),
  ('ROC', 'Asia/Taipei'),
  ('ROK', 'Asia/Seoul'),
  ('Singapore', 'Asia/Singapore'),
  ('Turkey', 'Europe/Istanbul'),
  ('US/Alaska', 'America/Anchorage'),
  ('US/Aleutian', 'America/Adak'),
  ('US/Arizona', 'America/Phoenix'),
  ('US/Central', 'America/Chicago'),
  ('US/East-Indiana', 'America/Indiana/Indianapolis'),
  ('US/Eastern', 'America/New_York'),
  ('US/Hawaii', 'Pacific/Honolulu'),
  ('US/Indiana-Starke', 'America/Indiana/Knox'),
  ('US/Michigan', 'America/Detroit'),
  ('US/Mountain', 'America/Denver'),
  ('US/Pacific', 'America/Los_Angeles'),
  ('US/Samoa', 'Pacific/Pago_Pago'),
  ('W-SU', 'Europe/Moscow'),
  ('America/Buenos_Aires', 'America/Argentina/Buenos_Aires'),
  ('America/Catamarca', 'America/Argentina/Catamarca'),
  ('America/Cordoba', 'America/Argentina/Cordoba'),
  ('America/Indianapolis', 'America/Indiana/Indianapolis'),
  ('America/Jujuy', 'America/Argentina/Jujuy'),
  ('America/Knox_IN', 'America/Indiana/Knox'),
  ('America/Louisville', 'America/Kentucky/Louisville'),
  ('America/Mendoza', 'America/Argentina/Mendoza'),
  ('Pacific/Samoa', 'Pacific/Pago_Pago'),
  ('Europe/Bratislava', 'Europe/Prague'),
  ('Europe/Busingen', 'Europe/Zurich'),
  ('Europe/Mariehamn', 'Europe/Helsinki'),
  ('Europe/Podgorica', 'Europe/Belgrade'),
  ('Europe/San_Marino', 'Europe/Rome'),
  ('Europe/Vatican', 'Europe/Rome'),
  ('America/Argentina/ComodRivadavia', 'America/Argentina/Catamarca'),
  ('America/Atka', 'America/Adak'),
  ('America/Ensenada', 'America/Tijuana'),
  ('America/Fort_Wayne', 'America/Indiana/Indianapolis'),
  ('America/Montreal', 'America/Toronto'),
  ('America/Nipigon', 'America/Toronto'),
  ('America/Pangnirtung', 'America/Iqaluit'),
  ('America/Porto_Acre', 'America/Rio_Branco'),
  ('America/Rainy_River', 'America/Winnipeg'),
  ('America/Rosario', 'America/Argentina/Cordoba'),
  ('America/Santa_Isabel', 'America/Tijuana'),
  ('America/Shiprock', 'America/Denver'),
  ('America/Thunder_Bay', 'America/Toronto'),
  ('America/Yellowknife', 'America/Edmonton'),
  ('Asia/Choibalsan', 'Asia/Ulaanbaatar'),
  ('Asia/Chongqing', 'Asia/Shanghai'),
  ('Asia/Harbin', 'Asia/Shanghai'),
  ('Asia/Kashgar', 'Asia/Urumqi'),
  ('Asia/Tel_Aviv', 'Asia/Jerusalem'),
  ('Australia/Canberra', 'Australia/Sydney'),
  ('Australia/Currie', 'Australia/Hobart'),
  ('Europe/Belfast', 'Europe/London'),
  ('Europe/Tiraspol', 'Europe/Chisinau'),
  ('Europe/Uzhgorod', 'Europe/Kyiv'),
  ('Europe/Zaporozhye', 'Europe/Kyiv'),
  ('Pacific/Enderbury', 'Pacific/Kanton'),
  ('Pacific/Johnston', 'Pacific/Honolulu'),
  ('America/Godthab', 'America/Nuuk'),
  ('Asia/Ashkhabad', 'Asia/Ashgabat'),
  ('Asia/Calcutta', 'Asia/Kolkata'),
  ('Asia/Chungking', 'Asia/Shanghai'),
  ('Asia/Dacca', 'Asia/Dhaka'),
  ('Asia/Istanbul', 'Europe/Istanbul'),
  ('Asia/Katmandu', 'Asia/Kathmandu'),
  ('Asia/Macao', 'Asia/Macau'),
  ('Asia/Rangoon', 'Asia/Yangon'),
  ('Asia/Saigon', 'Asia/Ho_Chi_Minh'),
  ('Asia/Thimbu', 'Asia/Thimphu'),
  ('Asia/Ujung_Pandang', 'Asia/Makassar'),
  ('Asia/Ulan_Bator', 'Asia/Ulaanbaatar'),
  ('Atlantic/Faeroe', 'Atlantic/Faroe'),
  ('Europe/Kiev', 'Europe/Kyiv'),
  ('Europe/Nicosia', 'Asia/Nicosia'),
  ('Africa/Asmera', 'Africa/Asmara'),
  ('Africa/Timbuktu', 'Africa/Bamako'),
  ('America/Coral_Harbour', 'America/Atikokan'),
  ('America/Kralendijk', 'America/Curacao'),
  ('America/Lower_Princes', 'America/Curacao'),
  ('America/Marigot', 'America/Port_of_Spain'),
  ('America/St_Barthelemy', 'America/Port_of_Spain'),
  ('America/Virgin', 'America/St_Thomas'),
  ('Antarctica/South_Pole', 'Antarctica/McMurdo'),
  ('Iceland', 'Atlantic/Reykjavik'),
  ('Arctic/Longyearbyen', 'Europe/Oslo'),
  ('Atlantic/Jan_Mayen', 'Europe/Oslo'),
  ('Pacific/Truk', 'Pacific/Chuuk'),
  ('Pacific/Yap', 'Pacific/Chuuk'),
  ('Pacific/Ponape', 'Pacific/Pohnpei')
ON CONFLICT (alias) DO UPDATE SET canonical = EXCLUDED.canonical

-- statement
-- ClickHouse `toTimeZone(ts, tz)` for UTC timestamps stored without time zone:
-- the wall-clock time in `tz`.
CREATE OR REPLACE FUNCTION to_timezone(ts timestamp, tz text) RETURNS timestamp
LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT ($1 AT TIME ZONE 'UTC') AT TIME ZONE
    COALESCE((SELECT canonical FROM timezone_aliases WHERE alias = $2), $2)
$$

-- statement
-- The UTC timestamp for wall-clock time `ts` in `tz` (inverse of to_timezone).
CREATE OR REPLACE FUNCTION from_timezone(ts timestamp, tz text) RETURNS timestamp
LANGUAGE sql STABLE PARALLEL SAFE AS $$
  SELECT ($1 AT TIME ZONE
    COALESCE((SELECT canonical FROM timezone_aliases WHERE alias = $2), $2)) AT TIME ZONE 'UTC'
$$

-- statement
-- ClickHouse `match(haystack, pattern)`.
CREATE OR REPLACE FUNCTION match(haystack text, pattern text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT $1 ~ $2 $$

-- statement
-- ClickHouse `multiMatchAny(haystack, patterns)`.
CREATE OR REPLACE FUNCTION multimatchany(haystack text, patterns text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE($1 ~ ANY($2), false) $$

-- statement
-- ClickHouse `multiSearchAny(haystack, needles)`: any needle is a substring.
CREATE OR REPLACE FUNCTION multisearchany(haystack text, needles text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT EXISTS (SELECT 1 FROM unnest($2) AS n WHERE strpos($1, n) > 0)
$$

-- statement
CREATE OR REPLACE FUNCTION multisearchanycaseinsensitive(haystack text, needles text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
  SELECT EXISTS (SELECT 1 FROM unnest($2) AS n WHERE strpos(lower($1), lower(n)) > 0)
$$

-- statement
-- ClickHouse `indexOf(array, element)`: 1-based position, 0 when missing.
CREATE OR REPLACE FUNCTION indexof(arr anycompatiblearray, element anycompatible) RETURNS integer
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$ SELECT COALESCE(array_position($1, $2), 0) $$
