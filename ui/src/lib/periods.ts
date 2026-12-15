// Dashboard periods, matching Plausible CE's period menu: the same choices, keyboard shortcuts,
// titles, intervals and back/forward stepping. Dates are "YYYY-MM-DD" strings in the site's time zone.
export type Period = 'realtime' | 'day' | '7d' | '28d' | '30d' | '91d' | 'month' | '6mo' | '12mo' | 'year' | 'all' | 'custom';
export const PERIODS: Period[] = ['realtime', 'day', '7d', '28d', '30d', '91d', 'month', '6mo', '12mo', 'year', 'all', 'custom'];
export const DEFAULT_PERIOD: Period = '28d';

const p2 = (n: number) => String(n).padStart(2, '0');
const toIso = (d: Date) => `${d.getUTCFullYear()}-${p2(d.getUTCMonth() + 1)}-${p2(d.getUTCDate())}`;
const fromIso = (s: string) => { const [y, m, d] = s.split('-').map(Number); return new Date(Date.UTC(y, (m || 1) - 1, d || 1)); };
export const addDays = (s: string, n: number) => { const d = fromIso(s); d.setUTCDate(d.getUTCDate() + n); return toIso(d); };
const addMonths = (s: string, n: number) => { const d = fromIso(s); return toIso(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + n, 1))); };
const monthOf = (s: string) => s.slice(0, 7);
const yearOf = (s: string) => s.slice(0, 4);

export function todayIso(tz: string): string {
  try { return new Intl.DateTimeFormat('en-CA', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date()); }
  catch { return toIso(new Date()); }
}

export interface PeriodItem { id: string; label: string; key: string; period: Period; date?: (today: string) => string }
/** Grouped like CE's menu. */
export const PERIOD_GROUPS: PeriodItem[][] = [
  [{ id: 'day', label: 'Today', key: 'D', period: 'day' }, { id: 'yesterday', label: 'Yesterday', key: 'E', period: 'day', date: (t) => addDays(t, -1) }, { id: 'realtime', label: 'Realtime', key: 'R', period: 'realtime' }],
  [{ id: '7d', label: 'Last 7 days', key: 'W', period: '7d' }, { id: '28d', label: 'Last 28 days', key: 'F', period: '28d' }, { id: '30d', label: 'Last 30 days', key: 'T', period: '30d' }, { id: '91d', label: 'Last 91 days', key: 'N', period: '91d' }],
  [{ id: 'month', label: 'Month to date', key: 'M', period: 'month' }, { id: 'lastmonth', label: 'Last month', key: 'P', period: 'month', date: (t) => addMonths(t, -1) }],
  [{ id: 'year', label: 'Year to date', key: 'Y', period: 'year' }, { id: '6mo', label: 'Last 6 months', key: 'S', period: '6mo' }, { id: '12mo', label: 'Last 12 months', key: 'L', period: '12mo' }],
  [{ id: 'all', label: 'All time', key: 'A', period: 'all' }],
];
export const PERIOD_ITEMS = PERIOD_GROUPS.flat();

export function isActive(item: PeriodItem, period: Period, date: string | undefined, today: string): boolean {
  if (item.period !== period) return false;
  const want = item.date ? item.date(today) : today, have = date || today;
  if (period === 'day') return want === have;
  if (period === 'month') return monthOf(want) === monthOf(have);
  if (period === 'year') return yearOf(want) === yearOf(have);
  return !date;
}

const fmt = (s: string, o: Intl.DateTimeFormatOptions) => new Intl.DateTimeFormat(undefined, { ...o, timeZone: 'UTC' }).format(fromIso(s));
export function periodTitle(period: Period, date: string | undefined, today: string): string {
  const d = date || today;
  switch (period) {
    case 'realtime': return 'Realtime';
    case 'day': return d === today ? 'Today' : d === addDays(today, -1) ? 'Yesterday' : fmt(d, { weekday: 'short', day: 'numeric', month: 'short', year: yearOf(d) === yearOf(today) ? undefined : 'numeric' });
    case 'month': return monthOf(d) === monthOf(today) ? 'Month to date' : fmt(d, { month: 'long', year: 'numeric' });
    case 'year': return yearOf(d) === yearOf(today) ? 'Year to date' : `Year of ${yearOf(d)}`;
    case 'custom': { const [a, b] = (date || '').split(','); return a && b ? `${fmt(a, { day: 'numeric', month: 'short' })} – ${fmt(b, { day: 'numeric', month: 'short', year: 'numeric' })}` : 'Custom range'; }
    default: return PERIOD_ITEMS.find((i) => i.period === period && !i.date)?.label || period;
  }
}

/** The previous/next day, month or year; null when stepping would leave the past. CE's ← → arrows. */
export function shiftDate(period: Period, date: string | undefined, dir: -1 | 1, today: string): string | null {
  const d = date || today;
  let next: string;
  if (period === 'day') next = addDays(d, dir);
  else if (period === 'month') next = addMonths(d, dir);
  else if (period === 'year') next = `${Number(yearOf(d)) + dir}-01-01`;
  else return null;
  if (period === 'day' ? next > today : period === 'month' ? monthOf(next) > monthOf(today) : yearOf(next) > yearOf(today)) return null;
  // Back to the current day/month/year: drop the date like CE does.
  if (period === 'day' ? next === today : period === 'month' ? monthOf(next) === monthOf(today) : yearOf(next) === yearOf(today)) return '';
  return next;
}

/** Intervals offered per period, as CE (server names: `date` is CE's `day`). */
export function intervalsFor(period: Period, date?: string): string[] {
  switch (period) {
    case 'realtime': return ['minute'];
    case 'day': return ['minute', 'hour'];
    case '7d': return ['hour', 'date'];
    case '28d': case '30d': case 'month': return ['date', 'week'];
    case '91d': case '6mo': case '12mo': case 'year': return ['date', 'week', 'month'];
    case 'all': return ['date', 'week', 'month'];
    case 'custom': {
      const [a, b] = (date || '').split(',');
      const days = a && b ? Math.round((fromIso(b).getTime() - fromIso(a).getTime()) / 864e5) + 1 : 30;
      return days <= 1 ? ['minute', 'hour'] : days <= 7 ? ['hour', 'date'] : days <= 31 ? ['date', 'week'] : ['date', 'week', 'month'];
    }
  }
}
export function defaultInterval(period: Period, date?: string): string {
  if (period === 'realtime') return 'minute';
  if (period === 'day') return 'hour';
  if (period === '6mo' || period === '12mo' || period === 'year' || period === 'all') return 'month';
  if (period === 'custom') { const iv = intervalsFor(period, date); return iv.includes('date') ? 'date' : 'hour'; }
  return 'date';
}
export const INTERVAL_LABEL: Record<string, string> = { minute: 'Minutes', hour: 'Hours', date: 'Days', week: 'Weeks', month: 'Months' };
