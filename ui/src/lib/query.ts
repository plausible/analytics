import { isoDate } from './format';

export type RangeKey = 'realtime' | 'day' | '7d' | '28d' | '30d' | '91d' | 'month' | '6mo' | '12mo' | 'year' | 'all' | 'custom';
export const RANGES: { key: RangeKey; label: string; title: string }[] = [
  { key: 'realtime', label: 'Realtime', title: 'Last 30 minutes' },
  { key: 'day', label: 'Today', title: 'Today' },
  { key: '7d', label: '7D', title: 'Last 7 days' },
  { key: '30d', label: '30D', title: 'Last 30 days' },
  { key: 'month', label: 'Month', title: 'This month' },
  { key: '12mo', label: '12M', title: 'Last 12 months' },
  { key: 'all', label: 'All', title: 'All time' },
];
export const INTERVALS: Record<RangeKey, string[]> = {
  realtime: ['minute'], day: ['hour'], '7d': ['date', 'hour'], '28d': ['date', 'week'], '30d': ['date', 'week'], '91d': ['date', 'week', 'month'], '6mo': ['month', 'week'], year: ['month', 'week'], month: ['date', 'week'],
  '12mo': ['month', 'week'], all: ['month', 'week'], custom: ['date', 'week', 'month'],
};
export const INTERVAL_LABEL: Record<string, string> = { minute: 'Minute', hour: 'Hour', date: 'Day', week: 'Week', month: 'Month' };

/** Today's date in the site's time zone. */
export function todayIn(tz: string): Date {
  try {
    const p = new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date());
    const [y, m, d] = p.split('-').map(Number); return new Date(y, m - 1, d);
  } catch { const n = new Date(); return new Date(n.getFullYear(), n.getMonth(), n.getDate()); }
}
const addDays = (d: Date, n: number) => new Date(d.getFullYear(), d.getMonth(), d.getDate() + n);
const monthStart = (d: Date, shift = 0) => new Date(d.getFullYear(), d.getMonth() + shift, 1);
const monthEnd = (d: Date, shift = 0) => new Date(d.getFullYear(), d.getMonth() + shift + 1, 0);

export interface Window { from: Date; to: Date }
/** The window the server resolves for a period (mirrors pl-stats period.rs), and the one before it. */
export function windows(key: RangeKey, tz: string, custom?: [string, string]): { cur: Window; prev: Window } | null {
  const t = todayIn(tz);
  let cur: Window;
  switch (key) {
    case 'day': cur = { from: t, to: t }; return { cur, prev: { from: addDays(t, -1), to: addDays(t, -1) } };
    case '7d': case '28d': case '30d': case '91d': { const n = parseInt(key, 10); const to = addDays(t, -1); cur = { from: addDays(to, -(n - 1)), to }; return { cur, prev: { from: addDays(cur.from, -n), to: addDays(cur.from, -1) } }; }
    case 'month': cur = { from: monthStart(t), to: monthEnd(t) }; return { cur, prev: { from: monthStart(t, -1), to: monthEnd(t, -1) } };
    case '6mo': cur = { from: monthStart(t, -5), to: monthEnd(t) }; return { cur, prev: { from: monthStart(t, -11), to: monthEnd(t, -6) } };
    case 'year': cur = { from: new Date(t.getFullYear(), 0, 1), to: new Date(t.getFullYear(), 11, 31) }; return { cur, prev: { from: new Date(t.getFullYear() - 1, 0, 1), to: new Date(t.getFullYear() - 1, 11, 31) } };
    case '12mo': cur = { from: monthStart(t, -12), to: monthEnd(t, -1) }; return { cur, prev: { from: monthStart(t, -24), to: monthEnd(t, -13) } };
    case 'custom': {
      if (!custom) return null;
      const [a, b] = custom.map((s) => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); });
      const days = Math.round((b.getTime() - a.getTime()) / 864e5) + 1;
      return { cur: { from: a, to: b }, prev: { from: addDays(a, -days), to: addDays(a, -1) } };
    }
    default: return null;
  }
}
export const windowParam = (w: Window) => `${isoDate(w.from)},${isoDate(w.to)}`;

export interface Filter { key: string; op: '==' | '!='; value: string }
export const DIMENSIONS: { key: string; label: string; hint: string }[] = [
  { key: 'event:page', label: 'Page', hint: 'Pathname' },
  { key: 'visit:entry_page', label: 'Entry page', hint: 'First page of a visit' },
  { key: 'visit:exit_page', label: 'Exit page', hint: 'Last page of a visit' },
  { key: 'visit:channel', label: 'Channel', hint: 'Organic Search, Direct…' },
  { key: 'visit:source', label: 'Source', hint: 'Google, Hacker News…' },
  { key: 'visit:referrer', label: 'Referrer URL', hint: 'Full referrer' },
  { key: 'visit:utm_medium', label: 'UTM medium', hint: 'utm_medium' },
  { key: 'visit:utm_source', label: 'UTM source', hint: 'utm_source' },
  { key: 'visit:utm_campaign', label: 'UTM campaign', hint: 'utm_campaign' },
  { key: 'visit:utm_content', label: 'UTM content', hint: 'utm_content' },
  { key: 'visit:utm_term', label: 'UTM term', hint: 'utm_term' },
  { key: 'visit:country', label: 'Country', hint: 'Two-letter code' },
  { key: 'visit:region', label: 'Region', hint: 'ISO 3166-2' },
  { key: 'visit:city', label: 'City', hint: 'GeoNames id' },
  { key: 'visit:device', label: 'Screen size', hint: 'Desktop, Mobile…' },
  { key: 'visit:browser', label: 'Browser', hint: 'Chrome, Safari…' },
  { key: 'visit:os', label: 'Operating system', hint: 'macOS, Windows…' },
  { key: 'event:goal', label: 'Goal', hint: 'Completed a goal' },
  { key: 'event:hostname', label: 'Hostname', hint: 'For multi-domain sites' },
];
export const dimLabel = (key: string): string => key.startsWith('event:props:') ? key.slice(12) : DIMENSIONS.find((d) => d.key === key)?.label ?? (key.endsWith('_name') ? dimLabel(key.slice(0, -5)) : key);
export const filtersParam = (fs: Filter[]) => fs.map((f) => `${f.key}${f.op}${f.value.replace(/;/g, '\;')}`).join(';');
export function parseFilters(s: string | null): Filter[] {
  if (!s) return [];
  return s.split(/(?<!\\);/).map((p) => { const m = p.match(/^([a-z_:A-Z0-9.\-]+?)(==|!=)(.*)$/); return m ? { key: m[1], op: m[2] as Filter['op'], value: m[3].replace(/\;/g, ';') } : null; }).filter(Boolean) as Filter[];
}

/** Current wall-clock time in `tz` as "YYYY-MM-DD HH:MM:SS", comparable with timeseries labels. */
export function nowIn(tz: string): string {
  try {
    const p = Object.fromEntries(new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit', hourCycle: 'h23' }).formatToParts(new Date()).map((x) => [x.type, x.value]));
    return `${p.year}-${p.month}-${p.day} ${p.hour}:${p.minute}:${p.second}`;
  } catch { return new Date().toISOString().slice(0, 19).replace('T', ' '); }
}
