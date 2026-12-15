// JSON client for the plausible-rs API. Every call is same-origin with the session cookie.
// Shapes follow the agreements with the server and import/export threads; see ui/API.md.

export class ApiError extends Error {
  constructor(public status: number, public code: string, message: string, public fields?: Record<string, string[]>) { super(message); }
}

type Fetcher = (path: string, init?: RequestInit) => Promise<Response>;
let fetcher: Fetcher = (path, init) => fetch(path, { credentials: 'same-origin', ...init });
export function setFetcher(f: Fetcher) { fetcher = f; }

let csrf: string | null = null;
export function setCsrf(t: string | null | undefined) { if (t) csrf = t; }
async function csrfToken(): Promise<string> {
  if (csrf) return csrf;
  try { const r = await fetcher('/api/auth/csrf', { headers: { accept: 'application/json' } }); const d = await r.json(); csrf = String(d.csrf ?? d.token ?? ''); } catch { csrf = ''; }
  return csrf!;
}

async function req<T>(method: string, path: string, body?: unknown, retried = false): Promise<T> {
  const headers: Record<string, string> = { accept: 'application/json' };
  const init: RequestInit = { method, headers };
  if (method !== 'GET') headers['x-csrf-token'] = await csrfToken();
  if (body instanceof FormData) init.body = body;
  else if (body !== undefined) { init.body = JSON.stringify(body); headers['content-type'] = 'application/json'; }
  const res = await fetcher(path, init);
  const text = await res.text();
  const data = text ? safeJson(text) : null;
  if (!res.ok) {
    if (res.status === 403 && method !== 'GET' && !retried) { csrf = null; return req<T>(method, path, body, true); }
    const err = (data && typeof data === 'object' ? data : {}) as { error?: string; error_code?: string; message?: string; errors?: Record<string, string[]> };
    // A team requires 2FA and this user has none: the app sends them to security settings.
    if (res.status === 403 && String(err.error ?? '').startsWith('force_2fa')) window.dispatchEvent(new CustomEvent('pl:force2fa'));
    const fields = err.errors ? Object.entries(err.errors).map(([k, v]) => `${k} ${v.join(', ')}`).join('; ') : '';
    throw new ApiError(res.status, String(err.error_code ?? err.error ?? res.status), String(err.message ?? err.error ?? (fields || res.statusText || 'Request failed')), err.errors);
  }
  return data as T;
}
function safeJson(t: string): unknown { try { return JSON.parse(t); } catch { return t; } }
const enc = encodeURIComponent;
export const get = <T>(p: string) => req<T>('GET', p);
export const post = <T>(p: string, b?: unknown) => req<T>('POST', p, b ?? {});
export const put = <T>(p: string, b?: unknown) => req<T>('PUT', p, b ?? {});
export const del = <T>(p: string) => req<T>('DELETE', p);
function qs(params: Record<string, string | number | boolean | undefined | null>) {
  const s = Object.entries(params).filter(([, v]) => v !== undefined && v !== null && v !== '').map(([k, v]) => `${k}=${enc(String(v))}`).join('&');
  return s ? '?' + s : '';
}

/* ---------- Accounts ---------- */
export type Theme = 'system' | 'light' | 'dark';
export interface TeamRef { identifier: string; name: string; role: Role; setup_complete?: boolean; force_2fa?: boolean }
export interface Me { id: number; name: string; email: string; theme: Theme; totp_enabled: boolean; email_verified?: boolean; previous_email?: string | null; has_password?: boolean; teams?: TeamRef[]; csrf?: string; must_enable_2fa?: boolean; avatar_url?: string | null }
export interface AuthConfig { registration: 'open' | 'invite_only' | 'closed'; first_launch: boolean; email_verification: boolean; mailer_configured: boolean; product_name?: string }
export const auth = {
  config: () => get<AuthConfig>('/api/auth/config'),
  me: () => get<Me>('/api/auth/me'),
  updateMe: (b: { name?: string; theme?: Theme }) => put<Me>('/api/auth/me', b),
  login: (email: string, password: string) => post<Me & { totp_required?: boolean }>('/api/auth/login', { email, password }),
  totpVerify: (code: string, recovery = false, remember_device = false) => recovery ? post<Me>('/api/auth/totp/recovery', { code }) : post<Me>('/api/auth/totp/verify', { code, remember_device }),
  logout: () => post('/api/auth/logout'),
  register: (b: { name: string; email: string; password: string; invitation_id?: string }) => post<Me>('/api/auth/register', b),
  verifyEmail: (code: string) => post('/api/auth/verify-email', { code }),
  resendVerification: () => post('/api/auth/verify-email/resend'),
  requestReset: (email: string) => post('/api/auth/password-reset/request', { email }),
  confirmReset: (token: string, password: string) => post('/api/auth/password-reset/confirm', { token, password }),
  changePassword: (old_password: string, password: string) => put('/api/auth/password', { old_password, password }),
  changeEmail: (email: string, password: string) => put<Me>('/api/auth/email', { email, password }),
  cancelEmailChange: () => post<Me>('/api/auth/me/email/cancel'),
  totpSetup: () => post<{ secret: string; otpauth_uri: string }>('/api/auth/totp/setup'),
  totpEnable: (code: string) => post<{ recovery_codes: string[] }>('/api/auth/totp/enable', { code }),
  totpDisable: (password: string) => post('/api/auth/totp/disable', { password }),
  recoveryCodes: (password: string) => post<{ recovery_codes: string[] }>('/api/auth/totp/recovery-codes', { password }),
  sessions: () => get<{ id: string; device: string; location?: string; last_used_at: string; inserted_at?: string; current: boolean }[]>('/api/auth/sessions'),
  deleteSession: (id: string) => del(`/api/auth/sessions/${encodeURIComponent(id)}`),
  logoutOthers: () => del('/api/auth/sessions/others'),
  apiKeys: () => get<{ id: number; name: string; key_prefix: string; scopes?: string[]; team?: string | null; inserted_at: string; last_used_at?: string | null }[]>('/api/auth/api-keys'),
  createApiKey: (name: string) => post<{ key: string; key_prefix: string; name: string }>('/api/auth/api-keys', { name }),
  deleteApiKey: (id: number) => del(`/api/auth/api-keys/${id}`),
  deleteAccount: (password: string) => post('/api/auth/delete', { password }),
};

/* ---------- Sites ---------- */
export type Role = 'owner' | 'admin' | 'editor' | 'viewer' | 'billing';
export interface SiteSummary { domain: string; timezone: string; role: Role; pinned?: boolean; team?: string | null; public?: boolean; visitors_24h?: number; change?: number | null; series?: number[] }
export type Installation = Record<string, boolean | string | null | undefined> & { installation_type?: string }
export interface Site { domain: string; timezone: string; public: boolean; role: Role; guest?: boolean; team?: string | null; has_imported_data?: boolean; stats_start_date?: string | null; installation?: Installation | null }
export interface Invitation { invitation_id: string; type: 'team' | 'guest' | 'transfer'; role: Role; site?: string | null; team?: { name: string; identifier: string } | null; inviter?: string; email?: string }
export interface Goal { id: number; event_name?: string | null; page_path?: string | null; currency?: string | null; display_name?: string | null; goal_type?: string }
export interface Funnel { id: number; name: string; steps: { goal_id: number; step_order?: number; display_name?: string | null; event_name?: string | null; page_path?: string | null; name?: string }[] }
export interface FunnelResult { name: string; steps: { name: string; visitors: number; conversion_rate: number; dropoff: number; dropoff_percentage: number }[] }
export interface SharedLink { slug: string; name: string; url: string; password_protected: boolean; inserted_at?: string }
export interface Member { user_id: number; name?: string; email: string; role: Role; guest?: boolean; inserted_at?: string }
export interface PendingInvite { invitation_id: string; email: string; role: Role; inserted_at?: string }
export interface Members { members: Member[]; invitations: PendingInvite[] }
export type ShieldKind = 'ip' | 'country' | 'page' | 'hostname';
export interface ShieldRule { id: string; value?: string; inet?: string; country_code?: string; page_path?: string; hostname?: string; description?: string | null }
export const shieldValue = (r: ShieldRule) => r.value ?? r.inet ?? r.country_code ?? r.page_path ?? r.hostname ?? ''
export interface EmailReports { weekly: { recipients: string[] } | null; monthly: { recipients: string[] } | null; spike: { threshold: number; recipients: string[] } | null; drop: { threshold: number; recipients: string[] } | null }
export interface SiteImport { id: number; source: 'csv' | 'google_analytics_4' | 'universal_analytics' | 'noop'; label: string; start_date: string; end_date: string; status: 'pending' | 'importing' | 'completed' | 'failed'; progress: number | null; pageviews: number | null; error?: string | null }
export interface ExportStatus { status: 'none' | 'preparing' | 'ready' | 'failed'; filename?: string; size_bytes?: number; expires_at?: string; download_url?: string }

const s = (d: string) => `/api/sites/${enc(d)}`;
export const sites = {
  list: () => get<SiteSummary[]>('/api/sites?stats=24h'),
  create: (b: { domain: string; timezone: string }) => post<Site>('/api/sites', b),
  get: (d: string) => get<Site>(s(d)),
  update: (d: string, b: Partial<Pick<Site, 'domain' | 'timezone' | 'public'>>) => put<Site>(s(d), b),
  updateTracker: (d: string, b: Installation) => put<Installation>(s(d) + '/tracker', b),
  remove: (d: string) => del(s(d)),
  pin: (d: string, pinned: boolean) => put(s(d) + '/pin', { pinned }),
  resetStats: (d: string) => post(s(d) + '/reset-stats'),
  transfer: (d: string, email: string) => post(s(d) + '/transfer', { email }),
  invitations: () => get<Invitation[]>('/api/invitations'),
  acceptInvitation: (id: string, team?: string) => post(`/api/invitations/${enc(id)}/accept`, team ? { team } : {}),
  rejectInvitation: (id: string) => post(`/api/invitations/${enc(id)}/reject`),
  goals: (d: string) => get<Goal[]>(s(d) + '/goals'),
  addGoal: (d: string, b: Omit<Goal, 'id'>) => post<Goal>(s(d) + '/goals', b),
  deleteGoal: (d: string, id: number) => del(s(d) + `/goals/${id}`),
  funnels: (d: string) => get<Funnel[]>(s(d) + '/funnels'),
  addFunnel: (d: string, b: { name: string; steps: { goal_id: number }[] }) => post<Funnel>(s(d) + '/funnels', b),
  deleteFunnel: (d: string, id: number) => del(s(d) + `/funnels/${id}`),
  funnelResult: (d: string, id: number, period: Record<string, string>) => get<FunnelResult>(s(d) + `/funnels/${id}` + qs(period)),
  props: (d: string) => get<string[]>(s(d) + '/custom-props'),
  /** Property keys seen in the period (CE: /api/stats/:domain/suggestions/prop_key). Used when no allowlist is set. */
  /** CE filter suggestions: /api/stats/:domain/suggestions/:name (or custom-prop-values/:key). Values for city are geoname ids. */
  suggest: (d: string, name: string, q: Record<string, string | undefined>) => get<{ value: string; label: string }[]>(`/api/stats/${enc(d)}/suggestions/${name.split('/').map(enc).join('/')}` + qs(q)),
  propKeysSeen: (d: string, q: Record<string, string | undefined>) => get<{ value: string; label: string }[]>(`/api/stats/${enc(d)}/suggestions/prop_key` + qs(q)).then((r) => r.map((x) => x.value)),
  addProp: (d: string, prop: string) => post(s(d) + '/custom-props', { prop }),
  deleteProp: (d: string, key: string) => del(s(d) + `/custom-props/${enc(key)}`),
  sharedLinks: (d: string) => get<SharedLink[]>(s(d) + '/shared-links'),
  addSharedLink: (d: string, b: { name: string; password?: string }) => post<SharedLink>(s(d) + '/shared-links', b),
  deleteSharedLink: (d: string, slug: string) => del(s(d) + `/shared-links/${enc(slug)}`),
  members: (d: string) => get<Members>(s(d) + '/members'),
  invite: (d: string, b: { email: string; role: Role }) => post(s(d) + '/invitations', b),
  updateMember: (d: string, userId: number, role: Role) => put(s(d) + `/members/${userId}`, { role }),
  removeMember: (d: string, userId: number) => del(s(d) + `/members/${userId}`),
  cancelInvitation: (d: string, id: string) => del(s(d) + `/invitations/${enc(id)}`),
  shields: (d: string, k: ShieldKind) => get<ShieldRule[]>(s(d) + `/shields/${k}`),
  addShield: (d: string, k: ShieldKind, b: { value: string; description?: string }) => post<ShieldRule>(s(d) + `/shields/${k}`, b),
  deleteShield: (d: string, k: ShieldKind, id: string) => del(s(d) + `/shields/${k}/${enc(id)}`),
  emailReports: (d: string) => get<EmailReports>(s(d) + '/email-reports'),
  updateEmailReports: (d: string, b: EmailReports) => put<EmailReports>(s(d) + '/email-reports', b),
  gsc: (d: string) => get<GscStatus>(s(d) + '/google-search'),
  gscAuthorize: (d: string) => post<{ redirect_url: string }>(s(d) + '/google-search/authorize'),
  gscSetProperty: (d: string, property: string) => put<GscStatus>(s(d) + '/google-search', { property }),
  gscUnlink: (d: string) => del(s(d) + '/google-search'),
  pluginTokens: (d: string) => get<{ id: string; description: string; hint: string; inserted_at: string; last_used_at?: string | null }[]>(s(d) + '/plugin-tokens'),
  addPluginToken: (d: string, description: string) => post<{ token: string; hint: string }>(s(d) + '/plugin-tokens', { description }),
  deletePluginToken: (d: string, id: string) => del(s(d) + `/plugin-tokens/${enc(id)}`),
  imports: (d: string) => get<SiteImport[]>(s(d) + '/imports'),
  importCsv: (d: string, files: FileList | File[]) => { const f = new FormData(); Array.from(files).forEach((x) => f.append('files[]', x)); return post<{ import_id: number; start_date: string; end_date: string; clamped: boolean }>(s(d) + '/imports/csv', f); },
  deleteImport: (d: string, id: number) => del(s(d) + `/imports/${id}`),
  ga4Properties: (d: string) => get<{ accounts: { name: string; properties: { name: string; id: string }[] }[] }>(s(d) + '/imports/ga4/properties'),
  ga4Import: (d: string, property: string) => post<{ import_id: number; start_date: string; end_date: string; clamped: boolean }>(s(d) + '/imports/ga4', { property }),
  ga4Authorize: (d: string) => post<{ redirect_url: string }>(s(d) + '/imports/ga4/authorize'),
  startExport: (d: string) => post<ExportStatus>(s(d) + '/exports'),
  latestExport: (d: string) => get<ExportStatus>(s(d) + '/exports/latest'),
  exportDownloadUrl: (d: string) => s(d) + '/exports/latest/download',
};

/* ---------- Shared dashboards ---------- */
export const share = {
  get: (domain: string, auth: string) => get<{ domain: string; timezone: string; public: boolean; shared_link?: { name: string; slug: string } | null; password_required: boolean }>(`/api/share/${enc(domain)}${qs({ auth })}`),
  unlock: (slug: string, password: string) => post(`/api/share/${enc(slug)}/auth`, { password }),
};

/* ---------- Teams ---------- */
export const teams = {
  update: (id: string, name: string) => put(`/api/teams/${enc(id)}`, { name }),
  force2fa: (id: string, on: boolean, password?: string) => post<TeamRef[]>(`/api/teams/${enc(id)}/force-2fa/${on ? 'enable' : 'disable'}`, on ? {} : { password }),
  members: (id: string) => get<Members>(`/api/teams/${enc(id)}/members`),
  updateMember: (id: string, userId: number, role: Role) => put(`/api/teams/${enc(id)}/members/${userId}`, { role }),
  removeMember: (id: string, userId: number) => del(`/api/teams/${enc(id)}/members/${userId}`),
  invite: (id: string, b: { email: string; role: Role }) => post(`/api/teams/${enc(id)}/invitations`, b),
  cancelInvitation: (id: string, inv: string) => del(`/api/teams/${enc(id)}/invitations/${enc(inv)}`),
};

/* ---------- Stats API v1 ---------- */
export type Metric = 'visitors' | 'visits' | 'pageviews' | 'views_per_visit' | 'bounce_rate' | 'visit_duration' | 'events' | 'conversion_rate' | 'time_on_page' | 'scroll_depth' | 'exit_rate';
export interface StatsQuery { site_id: string; period: string; date?: string; filters?: string; with_imported?: boolean; auth?: string }
type Agg = Record<string, { value: number; change?: number | null; comparison_value?: number | null }>;
export type CompareMode = 'previous_period' | 'year_over_year' | 'custom';
export interface Comparison { mode: CompareMode; from?: string; to?: string; matchDow: boolean }
/* ---------- Saved segments (CE internal API) ---------- */
export type V2Filter = [string, string, (string | number)[]] | unknown[];
export interface Segment { id: number; name: string; type: 'personal' | 'site'; segment_data: { filters: V2Filter[]; labels?: Record<string, string> }; owner_id?: number | null; owner_name?: string | null; inserted_at?: string; updated_at?: string }
export const segments = {
  list: (d: string) => get<Segment[]>(`/api/${enc(d)}/segments`),
  create: (d: string, b: Pick<Segment, 'name' | 'type' | 'segment_data'>) => post<Segment>(`/api/${enc(d)}/segments`, b),
  remove: (d: string, id: number) => del(`/api/${enc(d)}/segments/${id}`),
};

export interface GscStatus { configured: boolean; connected: boolean; email?: string | null; property?: string | null; properties?: string[] | null; error?: 'google_auth_error' | 'failed_to_list_sites' | null }
export interface SearchTerm { name: string; visitors: number; impressions: number; ctr: number; position: number }

export const stats = {
  /** CE StatsController.google_search_terms. Errors carry error_code (not_configured, unsupported_filters, period_too_recent). */
  searchTerms: (d: string, q: StatsQuery, limit = 9, page = 0, search = '') =>
    get<{ results: SearchTerm[] }>(`/api/stats/${enc(d)}/google-search-terms` + qs({ period: q.period, date: q.date, filters: q.filters, auth: q.auth, limit, page, search })).then((r) => r.results),
  /** CE dashboard comparison params; the response's `comparison` window feeds the dashed graph line. */
  aggregate: (q: StatsQuery, metrics: Metric[], cmp?: Comparison | null) =>
    get<{ results: Agg; comparison?: { from: string; to: string } | null }>('/api/v1/stats/aggregate' + qs({ ...q, metrics: metrics.join(','),
      comparison: cmp?.mode, compare_from: cmp?.mode === 'custom' ? cmp.from : undefined, compare_to: cmp?.mode === 'custom' ? cmp.to : undefined,
      match_day_of_week: cmp && cmp.mode !== 'custom' ? String(cmp.matchDow) : undefined })),
  timeseries: (q: StatsQuery, metric: Metric, interval: string) =>
    get<{ results: Record<string, number | string | null>[] }>('/api/v1/stats/timeseries' + qs({ ...q, metrics: metric, interval })).then((r) => r.results),
  /** Same, plus CE's `warning` (set when imported data covers the period but the interval is too short to graph it). */
  timeseriesMeta: (q: StatsQuery, metric: Metric, interval: string) =>
    get<{ results: Record<string, number | string | null>[]; warning?: string }>('/api/v1/stats/timeseries' + qs({ ...q, metrics: metric, interval })),
  breakdown: (q: StatsQuery, property: string, metrics: Metric[], limit = 9, page = 1) =>
    get<{ results: Record<string, string | number | null>[] }>('/api/v1/stats/breakdown' + qs({ ...q, property, metrics: metrics.join(','), limit, page })).then((r) => r.results),
  realtime: (site_id: string, auth?: string) => get<number>('/api/v1/stats/realtime/visitors' + qs({ site_id, auth })),
};
