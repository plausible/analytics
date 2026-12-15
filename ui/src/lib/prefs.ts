// Per-site dashboard preferences, kept in localStorage under the same keys Plausible CE uses
// (`<key>__<domain>`), with an in-memory fallback when storage is blocked (embedded dashboards).
const mem: Record<string, string> = {};
const ok = (() => { try { localStorage.setItem('__t', '1'); localStorage.removeItem('__t'); return true; } catch { return false; } })();

export function getPref(key: string, domain: string): string | null {
  const k = `${key}__${domain}`;
  return ok ? localStorage.getItem(k) : mem[k] ?? null;
}
export function setPref(key: string, domain: string, value: string) {
  const k = `${key}__${domain}`;
  if (ok) localStorage.setItem(k, value); else mem[k] = value;
}
