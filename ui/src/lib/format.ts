export function fmtNum(v: number | null | undefined): string {
  if (v == null || isNaN(v)) return '—';
  const a = Math.abs(v);
  if (a >= 1e9) return trim(v / 1e9) + 'B';
  if (a >= 1e6) return trim(v / 1e6) + 'M';
  if (a >= 1e4) return trim(v / 1e3) + 'k';
  return Math.round(v).toLocaleString('en-US');
}
const trim = (x: number) => x.toFixed(1).replace(/\.0$/, '');
export function fmtDuration(sec: number | null | undefined): string {
  if (sec == null || isNaN(sec)) return '—';
  const s = Math.round(sec), h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60;
  if (h) return `${h}h ${m}m`;
  if (m) return `${m}m ${String(r).padStart(2, '0')}s`;
  return `${r}s`;
}
export const fmtPct = (v: number | null | undefined, digits = 0) => v == null || isNaN(v) ? '—' : v.toFixed(digits) + '%';
export function fmtBytes(b?: number) { if (!b) return ''; const u = ['B', 'KB', 'MB', 'GB']; let i = 0; while (b >= 1024 && i < 3) { b /= 1024; i++; } return b.toFixed(i ? 1 : 0) + ' ' + u[i]; }
const MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
export function parseDate(s: string): Date { const [d, t] = s.split(/[ T]/); const [y, m, dd] = d.split('-').map(Number); const [hh = 0, mm = 0] = (t || '').split(':').map(Number); return new Date(y, m - 1, dd || 1, hh, mm); }
export function fmtDate(s: string, style: 'day' | 'month' | 'hour' | 'minute' | 'long' = 'day') {
  const d = parseDate(s);
  if (style === 'month') return `${MON[d.getMonth()]} ${d.getFullYear()}`;
  if (style === 'hour') return `${MON[d.getMonth()]} ${d.getDate()}, ${String(d.getHours()).padStart(2, '0')}:00`;
  if (style === 'minute') return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
  if (style === 'long') return `${MON[d.getMonth()]} ${d.getDate()}, ${d.getFullYear()}`;
  return `${MON[d.getMonth()]} ${d.getDate()}`;
}
export function isoDate(d: Date) { return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; }
export function timeAgo(s?: string | null) {
  if (!s) return 'never';
  const diff = (Date.now() - new Date(s).getTime()) / 1000;
  if (diff < 60) return 'just now';
  if (diff < 3600) return Math.floor(diff / 60) + ' min ago';
  if (diff < 86400) return Math.floor(diff / 3600) + ' hours ago';
  if (diff < 86400 * 30) return Math.floor(diff / 86400) + ' days ago';
  return fmtDate(isoDate(new Date(s)), 'long');
}
const regionNames = (() => { try { return new Intl.DisplayNames(['en'], { type: 'region' }); } catch { return null; } })();
export function countryName(code: string) { if (!code || code.length !== 2) return code || 'Unknown'; try { return regionNames?.of(code.toUpperCase()) || code; } catch { return code; } }
