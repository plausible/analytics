// Dev-only fake API (`npm run dev:mock`). It is dynamically imported in dev, so it never ships.
import { setFetcher } from './api';
import { isoDate } from './format';
import { todayIn, windows, type RangeKey } from './query';

const json = (d: unknown, status = 200) => new Response(JSON.stringify(d), { status, headers: { 'content-type': 'application/json' } });
const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));
const wave = (i: number, seed: number) => 1 + 0.16 * Math.sin(i * 0.75 + seed) + 0.09 * Math.sin(i * 2.3 + seed * 2.1);

const DATA: Record<string, [string, number][]> = {
  'visit:channel': [['Organic Search', 18920], ['Direct', 12140], ['Referral', 7410], ['Organic Social', 4830], ['Email', 2610], ['Paid Search', 1320]],
  'visit:source': [['Google', 16210], ['Direct / None', 12140], ['Hacker News', 4120], ['GitHub', 2630], ['DuckDuckGo', 1840], ['Reddit', 1510], ['Bing', 940], ['LinkedIn', 870]],
  'visit:utm_campaign': [['launch-week', 3120], ['december-digest', 1980], ['postgres-migration', 1240]],
  'visit:utm_medium': [['email', 2610], ['social', 1430], ['cpc', 1320]], 'visit:utm_source': [['newsletter', 2410], ['twitter', 1120]],
  'visit:utm_content': [], 'visit:utm_term': [],
  'event:page': [['/', 21430], ['/pricing', 9870], ['/docs/getting-started', 7650], ['/blog/postgres-only-analytics', 6120], ['/features', 4310], ['/changelog', 2980], ['/docs/api', 2210], ['/about', 1210]],
  'visit:entry_page': [['/', 18210], ['/blog/postgres-only-analytics', 5840], ['/docs/getting-started', 4970], ['/pricing', 3420], ['/features', 2160]],
  'visit:exit_page': [['/pricing', 8120], ['/', 7940], ['/docs/getting-started', 5130], ['/signup/complete', 3880]],
  'visit:country': [['US', 14120], ['DE', 6310], ['GB', 4280], ['IN', 3920], ['FR', 2410], ['CA', 2180], ['NL', 1730], ['SE', 1120], ['JP', 820]],
  'visit:region': [['US-CA', 4120], ['GB-ENG', 3760], ['DE-BY', 1870], ['US-NY', 1980], ['IN-KA', 1540]],
  'visit:city': [['2643743', 2840], ['2950159', 2210], ['5391959', 1920], ['5128581', 1760], ['1277333', 1430]],
  'visit:browser': [['Chrome', 24810], ['Safari', 11230], ['Firefox', 5470], ['Microsoft Edge', 3120], ['Arc', 1980]],
  'visit:os': [['Mac', 17420], ['Windows', 13310], ['iOS', 8240], ['Android', 5630], ['GNU/Linux', 3210]],
  'visit:device': [['Desktop', 30120], ['Mobile', 13480], ['Laptop', 3240], ['Tablet', 1370]],
  'event:goal': [['Visit /pricing', 9870], ['Outbound Link: Click', 2140], ['Signup', 1284], ['Purchase', 402]],
  'event:props:plan': [['Pro', 612], ['Starter', 424], ['Business', 248]],
};
const CITY_CC: Record<string, string> = { '2643743': 'GB', '2950159': 'DE', '5391959': 'US', '5128581': 'US', '1277333': 'IN' };
const NAMES: Record<string, string> = { 'US-CA': 'California', 'GB-ENG': 'England', 'DE-BY': 'Bavaria', 'US-NY': 'New York', 'IN-KA': 'Karnataka', '2643743': 'London', '2950159': 'Berlin', '5391959': 'San Francisco', '5128581': 'New York', '1277333': 'Bengaluru' };
const BASE = { visitors: 48210, visits: 63904, pageviews: 182113, views_per_visit: 2.85, bounce_rate: 41, visit_duration: 168, events: 190000 };
const CHANGE: Record<string, number> = { visitors: 12.4, visits: 9.8, pageviews: 15.1, views_per_visit: 4.7, bounce_rate: -3, visit_duration: 6 };
const FACTOR: Record<string, number> = { realtime: 0.0009, day: 0.034, '7d': 0.24, '28d': 0.93, '30d': 1, '91d': 3, '6mo': 6, year: 11.4, month: 0.27, '12mo': 11.4, all: 20.1, custom: 1 };

const state = {
  me: { id: 1, name: 'Sam Rivera', email: 'you@acme.com', theme: localStorage.getItem('pl-theme') || 'system', totp_enabled: false, email_verified: true, csrf: 'mock', teams: [{ identifier: 't1', name: 'Acme', role: 'owner', setup_complete: true }] } as Record<string, unknown>,
  loggedIn: !new URLSearchParams(location.search).has('loggedout'),
  sites: [
    { domain: 'acme.com', timezone: 'Europe/Berlin', role: 'owner', pinned: true, public: false, installation: { installation_type: 'manual', outbound_links: true, file_downloads: true }, has_imported_data: true },
    { domain: 'docs.acme.com', timezone: 'UTC', role: 'owner', pinned: false, public: true },
    { domain: 'blog.acme.com', timezone: 'UTC', role: 'admin', pinned: false, public: false },
  ] as Record<string, unknown>[],
  goals: [{ id: 1, event_name: 'Signup' }, { id: 2, event_name: 'Purchase', currency: 'USD' }, { id: 3, page_path: '/pricing' }] as Record<string, unknown>[],
  funnels: [{ id: 1, name: 'Signup flow', steps: [{ goal_id: 3, name: 'Visit /pricing' }, { goal_id: 1, name: 'Signup' }, { goal_id: 2, name: 'Purchase' }] }] as Record<string, unknown>[],
  props: ['plan', 'author'],
  links: [{ slug: 'k3j2', name: 'Investors', url: location.origin + '/share/acme.com?auth=k3j2', password_protected: true, inserted_at: '2026-10-02T10:00:00Z' }] as Record<string, unknown>[],
  members: [{ user_id: 1, name: 'Sam Rivera', email: 'you@acme.com', role: 'owner', guest: false }, { user_id: 2, name: 'Priya Raman', email: 'priya@acme.com', role: 'admin', guest: false }, { user_id: 3, name: 'Jonas Weber', email: 'jonas@agency.example', role: 'viewer', guest: true }] as Record<string, unknown>[],
  invites: [{ invitation_id: 'inv1', email: 'lena@acme.com', role: 'viewer', inserted_at: new Date(Date.now() - 2 * 864e5).toISOString() }] as Record<string, unknown>[],
  shields: { ip: [{ id: 'a', value: '203.0.113.42', description: 'Office network' }], country: [], page: [{ id: 'b', value: '/admin/**' }], hostname: [] } as Record<string, Record<string, unknown>[]>,
  reports: { weekly: { recipients: ['you@acme.com', 'priya@acme.com'] }, monthly: null, spike: { threshold: 200, recipients: ['you@acme.com'] }, drop: null } as Record<string, unknown>,
  imports: [
    { id: 1, source: 'google_analytics_4', label: 'Google Analytics 4 (properties/318402291)', start_date: '2021-01-01', end_date: '2024-03-14', status: 'completed', progress: null, pageviews: 5920000 },
    { id: 2, source: 'csv', label: 'CSV', start_date: '2024-03-15', end_date: '2024-11-30', status: 'completed', progress: null, pageviews: 2410000 },
  ] as Record<string, unknown>[],
  export: { status: 'none' } as Record<string, unknown>,
  keys: [{ id: 1, name: 'Grafana', key_prefix: 'pl_live_3e07', inserted_at: '2026-06-18T10:00:00Z', last_used_at: new Date(Date.now() - 864e5).toISOString() }] as Record<string, unknown>[],
};

function factor(p: URLSearchParams) {
  let f = FACTOR[p.get('period') || '30d'] ?? 1;
  if (p.get('period') === 'custom' && p.get('date')) { const [a, b] = p.get('date')!.split(','); f = (new Date(b).getTime() - new Date(a).getTime()) / 864e5 / 30 + 1 / 30; }
  if (p.get('filters')) f *= 0.34 ** p.get('filters')!.split(';').length;
  if (p.get('with_imported') !== 'true') f *= 0.97;
  return f;
}

async function handle(path: string, init: RequestInit = {}): Promise<Response> {
  await wait(120 + Math.random() * 180);
  const url = new URL(path, location.origin); const p = url.searchParams; const m = (init.method || 'GET').toUpperCase();
  const body = typeof init.body === 'string' ? JSON.parse(init.body) : {};
  const seg = url.pathname.split('/').filter(Boolean).map(decodeURIComponent);

  if (url.pathname === '/api/auth/csrf') return json({ csrf: 'mock' });
  if (url.pathname === '/api/auth/me') { if (!state.loggedIn) return json({ error: 'Not logged in' }, 401); if (m === 'PUT') Object.assign(state.me, body); return json(state.me); }
  if (url.pathname === '/api/auth/login') { if (body.password !== 'password1234') return json({ error: 'Wrong email or password' }, 401); state.loggedIn = true; return json(state.me.totp_enabled ? { totp_required: true } : state.me); }
  if (url.pathname === '/api/auth/totp/recovery') return json(state.me);
  if (url.pathname === '/api/auth/totp/verify') return body.code === '123456' ? json(state.me) : json({ error: 'That code is not right. Codes change every 30 seconds.' }, 422);
  if (url.pathname === '/api/auth/config') return json({ registration: 'open', first_launch: false, email_verification: true, mailer_configured: true });
  if (seg[0] === 'api' && seg[1] === 'teams') return json(m === 'GET' ? { members: [{ user_id: 1, name: 'Sam Rivera', email: 'you@acme.com', role: 'owner' }, { user_id: 2, name: 'Priya Raman', email: 'priya@acme.com', role: 'admin' }], invitations: [] } : {});
  if (url.pathname === '/api/auth/logout') { state.loggedIn = false; return json({}); }
  if (url.pathname === '/api/auth/register') return json({ ...state.me, email_verified: false });
  if (url.pathname === '/api/auth/totp/setup') return json({ secret: 'JBSWY3DPEHPK3PXPJBSWY3DP', otpauth_uri: 'otpauth://totp/Analytics:you@acme.com?secret=JBSWY3DPEHPK3PXP' });
  if (url.pathname === '/api/auth/totp/enable') { state.me.totp_enabled = true; return json({ recovery_codes: ['8f3k-2m9q', 'p4x7-1n6b', 'w2c9-7h3d', 'q8v1-5j2k', 'r6t3-9y4u', 'z1m8-3k7p'] }); }
  if (url.pathname === '/api/auth/totp/disable') { state.me.totp_enabled = false; return json({}); }
  if (url.pathname === '/api/auth/totp/recovery-codes') return json({ recovery_codes: ['a1b2-c3d4', 'e5f6-g7h8', 'i9j0-k1l2', 'm3n4-o5p6'] });
  if (url.pathname === '/api/auth/sessions') return json([{ id: '1', device: 'MacBook Pro · Chrome', location: 'Berlin, Germany', last_used_at: new Date().toISOString(), current: true }, { id: '2', device: 'iPhone · Safari', location: 'Berlin, Germany', last_used_at: new Date(Date.now() - 7200e3).toISOString(), current: false }]);
  if (url.pathname === '/api/auth/api-keys') { if (m === 'POST') { const k = { id: Date.now(), name: body.name, key_prefix: 'pl_live_7f3c', inserted_at: new Date().toISOString(), last_used_at: null }; state.keys.unshift(k); return json({ key: 'pl_live_7f3c9a1e4b2d8f60c5a7e9b13d4f2a68', key_prefix: 'pl_live_7f3c', name: body.name }); } return json(state.keys); }
  if (seg[0] === 'api' && seg[1] === 'auth') { if (seg[2] === 'api-keys' && m === 'DELETE') state.keys = state.keys.filter((k) => String(k.id) !== seg[3]); return json({}); }

  if (url.pathname === '/api/invitations') return json([{ invitation_id: 'i1', type: 'guest', site: 'shop.acme.com', role: 'viewer', inviter: 'priya@acme.com' }]);
  if (seg[1] === 'invitations') return json({});
  if (url.pathname === '/api/sites') {
    if (m === 'POST') { if (!body.domain) return json({ errors: { domain: ['can\'t be blank'] } }, 422); state.sites.push({ domain: body.domain, timezone: body.timezone, role: 'owner', public: false }); return json(state.sites[state.sites.length - 1]); }
    return json(state.sites.map((s, k) => ({ ...s, visitors_24h: Math.round([1842, 968, 611, 12][k] ?? 0), change: [12.4, 4.1, -6.3, null][k] ?? null, series: Array.from({ length: 24 }, (_, i) => Math.round(60 * wave(i, k) * (1 + i / 60))) })));
  }
  if (seg[0] === 'api' && seg[1] === 'sites' && seg[2]) {
    const site = state.sites.find((s) => s.domain === seg[2]); if (!site) return json({ error: 'Site not found' }, 404);
    const sub = seg[3];
    if (!sub) { if (m === 'PUT') Object.assign(site, body); if (m === 'DELETE') state.sites = state.sites.filter((s) => s !== site); return json(site); }
    if (sub === 'pin') { site.pinned = body.pinned; return json({}); }
    const list = (key: 'goals' | 'funnels' | 'links' | 'members', idKey = 'id') => {
      if (m === 'POST') { const it = { id: Date.now(), slug: 'n' + Date.now(), url: location.origin + '/share/x', inserted_at: new Date().toISOString(), ...body, steps: body.steps?.map((s: { goal_id: number }) => ({ ...s, name: String(state.goals.find((g) => g.id === s.goal_id)?.event_name ?? 'Goal') })) }; state[key].push(it); return json(it); }
      if (m === 'DELETE') { state[key] = state[key].filter((x) => String(x[idKey]) !== seg[4]); return json({}); }
      if (m === 'PUT') { const it = state[key].find((x) => String(x[idKey]) === seg[4]); if (it) Object.assign(it, body); return json(it); }
      return json(state[key]);
    };
    if (sub === 'goals') return list('goals');
    if (sub === 'funnels' && seg[4] && m === 'GET') { const f = factor(p); const v = [12940, 3120, 402].map((x) => Math.round(x * f)); return json({ name: 'Signup flow', steps: ['Visit /pricing', 'Signup', 'Purchase'].map((n, i) => ({ name: n, visitors: v[i], conversion_rate: (v[i] / v[0]) * 100, dropoff: i ? v[i - 1] - v[i] : 0, dropoff_percentage: i ? (1 - v[i] / v[i - 1]) * 100 : 0 })) }); }
    if (sub === 'funnels') return list('funnels');
    if (sub === 'shared-links') return list('links', 'slug');
    if (sub === 'invitations' || (sub === 'members' && seg[4] === 'invitations')) { if (m === 'DELETE') state.invites = state.invites.filter((i) => i.invitation_id !== seg[4]); else state.invites.push({ invitation_id: 'n' + Date.now(), email: body.email, role: body.role, inserted_at: new Date().toISOString() }); return json({}); }
    if (sub === 'members') { if (m === 'GET') return json({ members: state.members, invitations: state.invites }); return list('members', 'user_id'); }
    if (sub === 'tracker') { site.installation = body; return json(body); }
    if (sub === 'custom-props') { if (m === 'POST') state.props.push(body.prop); if (m === 'DELETE') state.props = state.props.filter((k) => k !== seg[4]); return json(state.props); }
    if (sub === 'shields') { const k = seg[4]; if (m === 'POST') state.shields[k].push({ id: String(Date.now()), ...body }); if (m === 'DELETE') state.shields[k] = state.shields[k].filter((r) => r.id !== seg[5]); return json(state.shields[k]); }
    if (sub === 'email-reports') { if (m === 'PUT') state.reports = body; return json(state.reports); }
    if (sub === 'integrations') return json({ configured: true, connected: false });
    if (sub === 'plugin-tokens') return m === 'POST' ? json({ id: 'x', token: 'pl_plugin_4b2d8f60c5a7e9b1' }) : json([]);
    if (sub === 'imports') {
      if (seg[4] === 'csv') { const it = { id: Date.now(), source: 'csv', label: 'CSV', start_date: '2022-06-01', end_date: '2023-12-31', status: 'importing', progress: null, pageviews: null }; state.imports.push(it); setTimeout(() => Object.assign(it, { status: 'completed', pageviews: 1240000 }), 6000); return json({ import_id: it.id, start_date: it.start_date, end_date: it.end_date, clamped: false }); }
      if (seg[4] === 'ga4' && seg[5] === 'authorize') return json({ redirect_url: location.pathname + '?ga4=pick' });
      if (seg[4] === 'ga4' && seg[5] === 'properties') return json({ accounts: [{ name: 'Acme Inc', properties: [{ name: 'acme.com – GA4', id: 'properties/318402291' }, { name: 'docs.acme.com', id: 'properties/318402777' }] }] });
      if (seg[4] === 'ga4') { const it = { id: Date.now(), source: 'google_analytics_4', label: `Google Analytics 4 (${body.property})`, start_date: '2020-01-01', end_date: '2020-12-31', status: 'importing', progress: 0.2, pageviews: null }; state.imports.push(it); setTimeout(() => Object.assign(it, { progress: 0.7 }), 3000); setTimeout(() => Object.assign(it, { status: 'completed', progress: null, pageviews: 880000 }), 7000); return json({ import_id: it.id, start_date: it.start_date, end_date: it.end_date, clamped: true }); }
      if (m === 'DELETE') { state.imports = state.imports.filter((i) => String(i.id) !== seg[4]); return json({}); }
      return json(state.imports);
    }
    if (sub === 'exports') {
      if (m === 'POST') { state.export = { status: 'preparing' }; setTimeout(() => { state.export = { status: 'ready', filename: 'acme_com_20261208.zip', size_bytes: 14_900_000, expires_at: new Date(Date.now() + 864e5).toISOString(), download_url: '#' }; }, 4000); }
      return json(state.export);
    }
    return json({});
  }

  if (seg[1] === 'share') { if (seg[3] === 'auth') { (state as Record<string, unknown>).unlocked = true; return json({}); } return json({ domain: seg[2], timezone: 'UTC', public: false, shared_link: { name: 'Investors', slug: p.get('auth') }, password_required: !(state as Record<string, unknown>).unlocked }); }
  if (url.pathname === '/api/v1/stats/realtime/visitors') return json(Math.round(38 * wave(Date.now() / 60000, 1)));
  if (url.pathname === '/api/v1/stats/aggregate') {
    const f = factor(p); const out: Record<string, { value: number; change?: number | null }> = {};
    for (const k of (p.get('metrics') || '').split(',')) { const b = (BASE as Record<string, number>)[k] ?? 0; out[k] = { value: ['visitors', 'visits', 'pageviews', 'events'].includes(k) ? Math.round(b * f) : b, change: p.get('compare') ? CHANGE[k] ?? null : undefined }; }
    return json({ results: out });
  }
  if (url.pathname === '/api/v1/stats/timeseries') {
    const metric = p.get('metrics') || 'visitors', iv = p.get('interval') || 'date', period = (p.get('period') || '30d') as RangeKey;
    const tz = 'UTC'; const t = todayIn(tz); const pts: string[] = [];
    if (iv === 'minute') for (let i = 29; i >= 0; i--) { const d = new Date(Date.now() - i * 60000); pts.push(`${isoDate(d)} ${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}:00`); }
    else if (iv === 'hour') { const w = period === 'day' ? { cur: { from: t, to: t } } : windows(period === 'custom' ? 'custom' : period, tz, p.get('date')?.split(',') as [string, string]); const from = w!.cur.from, to = w!.cur.to; for (let d = new Date(from); d <= new Date(to.getTime() + 864e5 - 1); d = new Date(d.getTime() + 3600e3)) pts.push(`${isoDate(d)} ${String(d.getHours()).padStart(2, '0')}:00:00`); }
    else { const w = period === 'all' ? { cur: { from: new Date(t.getFullYear() - 2, t.getMonth(), 1), to: t } } : windows(period, tz, p.get('date')?.split(',') as [string, string]); const step = iv === 'month' ? 'm' : iv === 'week' ? 7 : 1;
      for (let d = new Date(w!.cur.from); d <= w!.cur.to; d = step === 'm' ? new Date(d.getFullYear(), d.getMonth() + 1, 1) : new Date(d.getFullYear(), d.getMonth(), d.getDate() + (step as number))) pts.push(isoDate(d)); }
    const f = factor(p); const n = pts.length; const isCount = ['visitors', 'visits', 'pageviews'].includes(metric); const b = (BASE as Record<string, number>)[metric];
    const seed = (p.get('date') || '').length % 5 + metric.length;
    return json({ results: pts.map((date, i) => ({ date, [metric]: isCount ? Math.round(((b * f) / n) * wave(i, seed) * (iv === 'minute' ? 30 : 1) * (iv === 'minute' ? 0.03 : 1)) : +(b * (1 + (wave(i, seed) - 1) * 0.35)).toFixed(2) })) });
  }
  if (url.pathname === '/api/v1/stats/breakdown') {
    const prop = p.get('property') || ''; const rows = DATA[prop] || []; const f = factor(p); const metrics = (p.get('metrics') || 'visitors').split(',');
    const key = prop.startsWith('event:props:') ? prop.slice(12) : prop.split(':').pop()!;
    if (Number(p.get('page') || 1) > 1) return json({ results: [] });
    return json({ results: rows.slice(0, Number(p.get('limit') || 9)).map(([name, v], i) => {
      const r: Record<string, unknown> = { [key]: name }; if (NAMES[name]) r[key + '_name'] = NAMES[name]; if (key === 'city' && CITY_CC[name]) r.country_code = CITY_CC[name];
      const L = name.length;
      for (const m2 of metrics) r[m2] = ({ visitors: Math.round(v * f), visits: Math.round(v * f * 1.3), pageviews: Math.round(v * f * 1.6), events: Math.round(v * f * 1.2), bounce_rate: 28 + ((L * 7 + i * 13) % 38), visit_duration: 55 + ((L * 31 + i * 17) % 260), time_on_page: 25 + ((L * 13 + i * 7) % 190), scroll_depth: 32 + ((L * 11 + i * 5) % 58), conversion_rate: (v / 48210) * 100 } as Record<string, number>)[m2];
      return r;
    }) });
  }
  return json({ error: 'Not found in mock' }, 404);
}

export function installMock() {
  setFetcher((path, init) => handle(path, init));
  console.info('[mock] Using the in-browser fake API. Password for sign-in: password1234, 2FA code: 123456');
}
