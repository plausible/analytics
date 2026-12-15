/**
 * Building blocks with Plausible CE v3.2.2's markup and Tailwind classes, so the dashboard
 * looks and behaves 1:1 like CE (assets/js/dashboard/components/*, stats/reports/list.tsx, ...).
 */
import type { ComponentChildren, JSX } from 'preact';
import { useEffect, useRef, useState } from 'preact/hooks';
import { ChevronDownIcon } from '@heroicons/react/20/solid';
import { ArrowDownRightIcon, ArrowUpRightIcon } from '@heroicons/react/24/solid';
import { isDark } from '../lib/theme';

export const cx = (...c: (string | false | null | undefined)[]) => c.filter(Boolean).join(' ');

/* ---------- popover.tsx ---------- */
export const popover = {
  transition: {
    fullwidth: 'z-10 absolute left-0 right-0 origin-top',
    left: 'z-10 absolute left-0 origin-top-left',
    right: 'z-10 absolute right-0 origin-top-right',
  },
  panel: 'flex flex-col gap-0.5 p-1 focus:outline-hidden rounded-md shadow-lg bg-white dark:bg-gray-800 ring-1 ring-black/5 font-medium text-gray-800 dark:text-gray-200',
  toggle: {
    rounded: 'flex items-center rounded text-sm leading-tight h-9 transition-all duration-150',
    shadow: 'bg-white dark:bg-gray-750 shadow-sm text-gray-800 dark:text-gray-200 dark:hover:bg-gray-700',
    ghost: 'text-gray-700 dark:text-gray-100 hover:bg-gray-200 dark:hover:bg-gray-900',
    truncatedText: 'truncate block font-medium',
    linkLike: 'text-gray-700 dark:text-gray-300 hover:text-gray-900 dark:hover:text-gray-100 transition-colors duration-150',
  },
  item: 'flex items-center justify-between px-4 py-2.5 text-sm leading-tight rounded-md cursor-pointer '
    + 'data-[selected=true]:bg-gray-100 data-[selected=true]:dark:bg-gray-700 data-[selected=true]:text-gray-900 data-[selected=true]:dark:text-gray-100 data-[selected=true]:font-semibold '
    + 'hover:bg-gray-100 hover:text-gray-900 dark:hover:bg-gray-700 dark:hover:text-gray-100 focus-within:bg-gray-100 focus-within:text-gray-900 dark:focus-within:bg-gray-700 dark:focus-within:text-gray-100',
};
export const datemenuButton = cx(popover.toggle.rounded, popover.toggle.shadow, 'justify-between px-2 w-full');
export const MenuSeparator = () => <div class="my-1 border-gray-200 dark:border-gray-500 border-b" role="separator" />;
export const DateMenuChevron = () => <ChevronDownIcon className="hidden lg:inline-block h-4 w-4 md:h-5 md:w-5 ml-1 md:ml-2 text-gray-500" />;
export function KeybindHint({ children }: { children: ComponentChildren }) {
  return <kbd class="rounded bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-600 px-1.5 font-medium text-xs text-gray-400">{children}</kbd>;
}

/** A Headless-UI-like popover: closes on outside click and Escape. */
export function usePopover() {
  const [open, setOpen] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const down = (e: MouseEvent) => { if (ref.current && !ref.current.contains(e.target as Node)) setOpen(false); };
    const key = (e: KeyboardEvent) => { if (e.key === 'Escape') { e.stopPropagation(); setOpen(false); } };
    document.addEventListener('mousedown', down); document.addEventListener('keydown', key, true);
    return () => { document.removeEventListener('mousedown', down); document.removeEventListener('keydown', key, true); };
  }, [open]);
  return { open, setOpen, ref, toggle: () => setOpen(!open), close: () => setOpen(false) };
}

/* ---------- tabs.tsx ---------- */
export const TabWrapper = ({ children, class: c }: { children: ComponentChildren; class?: string }) =>
  <div class={cx('flex text-xs font-medium text-gray-500 dark:text-gray-400 space-x-2 items-baseline', c)} role="tablist">{children}</div>;
const tabText = (active: boolean) => cx('truncate text-left transition-colors duration-150',
  active ? 'text-indigo-600 dark:text-indigo-500 font-bold underline decoration-2 decoration-indigo-600 dark:decoration-indigo-500' : 'hover:text-indigo-700 dark:hover:text-indigo-400 cursor-pointer');
export function TabButton({ active, onClick, children }: { active: boolean; onClick: () => void; children: ComponentChildren }) {
  return <button class="rounded-sm" role="tab" aria-selected={active} onClick={onClick}><span class={tabText(active)}>{children}</span></button>;
}
export function DropdownTabButton({ active, children, options }: { active: boolean; children: ComponentChildren; options: { label: string; selected: boolean; onClick: () => void }[] }) {
  const p = usePopover();
  return <div ref={p.ref} class="md:relative">
    <button class="inline-flex justify-between rounded-xs" aria-expanded={p.open} aria-haspopup="menu" onClick={p.toggle}>
      <span class={tabText(active)}>{children}</span>
      <ChevronDownIcon className="-mr-1 ml-1 h-4 w-4" aria-hidden="true" />
    </button>
    {p.open && <div class={cx(popover.transition.left, 'mt-2 md:left-auto md:w-56 md:origin-top-right right-0')}>
      <div class={popover.panel} role="menu">
        {options.map((o) => <button key={o.label} role="menuitemradio" aria-checked={o.selected} data-selected={o.selected} class={cx('w-full text-left', popover.item)} onClick={() => { o.onClick(); p.close(); }}>{o.label}</button>)}
      </div>
    </div>}
  </div>;
}

/* ---------- report building blocks ---------- */
export const reportCard = 'relative min-h-[436px] w-full mt-5 p-4 flex flex-col bg-white dark:bg-gray-900 shadow-sm rounded-md md:min-h-initial md:h-[27.25rem] md:w-[calc(50%-10px)] md:ml-[10px] md:mr-[10px] first:ml-0 last:mr-0';
export const ReportTitle = ({ children }: { children: ComponentChildren }) => <h3 class="font-bold dark:text-gray-100">{children}</h3>;
export function Loading({ minHeight = 380 }: { minHeight?: number }) {
  return <div class="w-full flex flex-col justify-center" style={{ minHeight }}><div class="mx-auto loading"><div /></div></div>;
}
export function NoData({ minHeight = 380, children = 'No data yet' }: { minHeight?: number; children?: ComponentChildren }) {
  return <div class="w-full h-full flex flex-col justify-center" style={{ minHeight }}><div class="mx-auto font-medium text-gray-500 dark:text-gray-400 text-center">{children}</div></div>;
}
const detailsIcon = <svg class="feather mr-1" style={{ marginTop: '-2px' }} xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M8 3H5a2 2 0 0 0-2 2v3m18 0V5a2 2 0 0 0-2-2h-3m0 18h3a2 2 0 0 0 2-2v-3M3 16v3a2 2 0 0 0 2 2h3" /></svg>;
export function MoreLink({ onClick, class: c = 'mt-3' }: { onClick: () => void; class?: string }) {
  return <div class={cx('w-full text-center', c)}>
    <button onClick={onClick} class="leading-snug font-bold text-sm text-gray-500 dark:text-gray-400 hover:text-gray-600 dark:hover:text-gray-300 transition-colors duration-150 tracking-wide">{detailsIcon}DETAILS</button>
  </div>;
}

/** Bar colours per report, as CE: Sources blue, Pages/Locations orange, Devices green, Behaviours red. */
export const BAR = {
  sources: 'bg-blue-50 group-hover/row:bg-blue-100',
  pages: 'bg-orange-50 group-hover/row:bg-orange-100',
  locations: 'bg-orange-50 group-hover/row:bg-orange-100',
  devices: 'bg-green-50 group-hover/row:bg-green-100',
  behaviours: 'bg-red-50 group-hover/row:bg-red-100',
};

export interface ListCol { key: string; label: string; render: (row: Record<string, unknown>) => ComponentChildren; hiddenOnMobile?: boolean; showOnHover?: boolean }
const ROW_HEIGHT = 32, ROW_GAP = 4, MAX_ITEMS = 9;
/** stats/reports/list.tsx: header row, up to 9 bar rows with an icon, and the metric columns. */
export function ListReport({ keyLabel, rows, cols, color, name, icon, onPick, externalUrl, colMinWidth = 70 }: {
  keyLabel: string; rows: Record<string, unknown>[]; cols: ListCol[]; color: string; name: (r: Record<string, unknown>) => string;
  icon?: (r: Record<string, unknown>) => ComponentChildren; onPick?: (r: Record<string, unknown>) => void; externalUrl?: (r: Record<string, unknown>) => string | null; colMinWidth?: number;
}) {
  const list = rows.slice(0, MAX_ITEMS);
  const max = Math.max(1e-9, ...list.map((r) => Number(r.visitors) || 0));
  return <div class="h-full flex flex-col">
    <div style={{ height: ROW_HEIGHT }}>
      <div class="pt-3 w-full text-xs font-semibold text-gray-500 flex items-center dark:text-gray-400">
        <span class="grow truncate">{keyLabel}</span>
        {cols.filter((c) => !c.showOnHover).map((c) => <div key={c.key} class={cx('text-right', c.hiddenOnMobile && 'hidden md:block')} style={{ minWidth: colMinWidth }}>{c.label}</div>)}
      </div>
    </div>
    <div class="group/report" style={{ minHeight: (ROW_HEIGHT + ROW_GAP) * (MAX_ITEMS - 1) + ROW_HEIGHT }}>
      {list.map((r, i) => {
        const n = name(r); const url = externalUrl?.(r);
        return <div key={n + i} style={{ minHeight: ROW_HEIGHT }}>
          <div class="group/row flex w-full items-center hover:bg-gray-100/60 dark:hover:bg-gray-850 rounded-sm" style={{ marginTop: ROW_GAP }}>
            <div class="grow w-full overflow-hidden">
              <div class="w-full h-full relative">
                <div class={cx('absolute top-0 left-0 h-full rounded-sm', color, 'dark:bg-gray-500/15 dark:group-hover/row:bg-gray-500/30')} style={{ width: ((Number(r.visitors) || 0) / max) * 100 + '%' }} />
                <div class="flex justify-start items-center gap-x-1.5 px-2 py-1.5 text-sm dark:text-gray-300 relative z-9 break-all w-full">
                  <span class="max-w-max w-full flex items-center md:overflow-hidden">
                    {onPick ? <button class="flex items-center w-full text-left hover:underline md:overflow-hidden" onClick={() => onPick(r)}>{icon?.(r)}<span class="w-full md:truncate">{n}</span></button>
                      : <>{icon?.(r)}<span class="w-full md:truncate">{n}</span></>}
                  </span>
                  {url && <a target="_blank" rel="noreferrer" href={url} class="invisible md:group-hover/row:visible" aria-label={`Open ${n}`}>
                    <svg xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24" class="inline size-3.5 mb-0.5 text-gray-600 dark:text-gray-400 hover:text-gray-800 dark:hover:text-gray-200"><path stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M9 5H5a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-4M12 12l9-9-.303.303M14 3h7v7" /></svg>
                  </a>}
                </div>
              </div>
            </div>
            {cols.map((c, ci) => {
              // CE: the % column slides in from the right while the list is hovered, pushing the others left.
              const hi = cols.findIndex((x) => x.showOnHover);
              const slide = c.showOnHover ? 'translate-x-[100%] opacity-0 transition-all duration-150 md:group-hover/report:translate-x-0 md:group-hover/report:opacity-100'
                : hi !== -1 && ci < hi ? 'transition-transform duration-150 translate-x-[100%] md:group-hover/report:translate-x-0' : '';
              return <div key={c.key} class={cx('text-right', c.hiddenOnMobile && 'hidden md:block', slide)} style={{ width: colMinWidth, minWidth: colMinWidth }}>
                <span class={cx('font-medium text-sm text-right', c.showOnHover ? 'text-gray-500 group-hover/row:text-gray-800 dark:group-hover/row:text-gray-200' : 'text-gray-800 dark:text-gray-200')}>{c.render(r)}</span>
              </div>;
            })}
          </div>
        </div>;
      })}
    </div>
  </div>;
}

/* ---------- change-arrow.tsx ---------- */
export function ChangeArrow({ change, invert, class: c, suffix = '%' }: { change: number; invert?: boolean; class?: string; suffix?: string }) {
  const color = change > 0 !== !!invert ? 'text-green-500' : 'text-red-400';
  const ic = cx(color, 'mb-0.5 inline-block size-3 stroke-[1px] stroke-current');
  const icon = change > 0 ? <ArrowUpRightIcon className={ic} /> : change < 0 ? <ArrowDownRightIcon className={ic} /> : null;
  const abs = Math.abs(change);
  return <span class={c}>{icon}{`${icon ? ' ' : ''}${abs >= 100 ? Math.round(abs) : Math.round(abs * 10) / 10}${suffix}`}</span>;
}

/* ---------- icons beside report rows ---------- */
const needsWhiteBg = (n: string) => /github|chatgpt\.com/i.test(n);
export function SourceFavicon({ name, class: c = 'size-4 mr-2' }: { name: string; class?: string }) {
  return <img alt="" referrerPolicy="no-referrer" loading="lazy" class={cx(c, needsWhiteBg(name) && 'dark:bg-white dark:border dark:border-white dark:rounded-full')}
    src={`/favicon/sources/${encodeURIComponent(name)}${isDark() ? '?ui-mode=dark' : ''}`} />;
}
export function flagEmoji(code: string): string {
  const cc = (code || '').toUpperCase();
  if (!/^[A-Z]{2}$/.test(cc)) return '';
  return String.fromCodePoint(...[...cc].map((ch) => 0x1f1e6 + ch.charCodeAt(0) - 65));
}
export const Flag = ({ code }: { code: string }) => { const f = flagEmoji(code); return f ? <span class="mr-2">{f}</span> : null; };

// CE's stats/devices/index.js
const BROWSER_ICONS: Record<string, string> = {
  Chrome: 'chrome.svg', curl: 'curl.svg', Safari: 'safari.png', Firefox: 'firefox.svg', 'Microsoft Edge': 'edge.svg', Edge: 'edge.svg', Vivaldi: 'vivaldi.svg',
  Opera: 'opera.svg', 'Samsung Browser': 'samsung-internet.svg', Chromium: 'chromium.svg', 'UC Browser': 'uc.svg', 'Yandex Browser': 'yandex.png',
  'DuckDuckGo Privacy Browser': 'duckduckgo.svg', 'MIUI Browser': 'miui.webp', 'Huawei Browser Mobile': 'huawei.png', 'QQ Browser': 'qq.png', Ecosia: 'ecosia.png', 'vivo Browser': 'vivo.png',
};
const OS_ICONS: Record<string, string> = {
  iOS: 'ios.png', Mac: 'mac.png', macOS: 'mac.png', Windows: 'windows.png', 'Windows Phone': 'windows.png', Android: 'android.png', 'GNU/Linux': 'gnu_linux.png', Linux: 'gnu_linux.png',
  Ubuntu: 'ubuntu.png', 'Chrome OS': 'chrome_os.png', iPadOS: 'ipad_os.png', 'Fire OS': 'fire_os.png', HarmonyOS: 'harmony_os.png', Tizen: 'tizen.png',
  PlayStation: 'playstation.png', KaiOS: 'kai_os.png', Fedora: 'fedora.png', FreeBSD: 'freebsd.png',
};
export const BrowserIcon = ({ name }: { name: string }) => <img alt="" class="w-4 h-4 mr-2" src={`/images/icon/browser/${BROWSER_ICONS[name] || 'fallback.svg'}`} />;
export const OsIcon = ({ name }: { name: string }) => <img alt="" class="w-4 h-4 mr-2" src={`/images/icon/os/${OS_ICONS[name] || 'fallback.svg'}`} />;
const svgProps = { xmlns: 'http://www.w3.org/2000/svg', width: 16, height: 16, viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor', 'stroke-width': 2, 'stroke-linecap': 'round', 'stroke-linejoin': 'round', class: 'feather -mt-px mr-2' } as unknown as JSX.SVGAttributes<SVGSVGElement>;
export function ScreenIcon({ name }: { name: string }) {
  if (name === 'Mobile') return <svg {...svgProps}><rect x="5" y="2" width="14" height="20" rx="2" ry="2" /><line x1="12" y1="18" x2="12" y2="18" /></svg>;
  if (name === 'Tablet') return <svg {...svgProps}><rect x="4" y="2" width="16" height="20" rx="2" ry="2" transform="rotate(180 12 12)" /><line x1="12" y1="18" x2="12" y2="18" /></svg>;
  if (name === 'Laptop') return <svg {...svgProps}><rect x="2" y="3" width="20" height="14" rx="2" ry="2" /><line x1="2" y1="20" x2="22" y2="20" /></svg>;
  if (name === 'Desktop') return <svg {...svgProps}><rect x="2" y="3" width="20" height="14" rx="2" ry="2" /><line x1="8" y1="21" x2="16" y2="21" /><line x1="12" y1="17" x2="12" y2="21" /></svg>;
  return null;
}

/* ---------- util/number-formatter.ts ---------- */
export function shortNum(num: number): string {
  const f = (n: number, d: number, big: number, suf: string) => { const x = n / d; return (x === Math.floor(x) || n >= big ? Math.floor(x) : Math.floor(x * 10) / 10) + suf; };
  if (num >= 1e3 && num < 1e6) return f(num, 1e3, 1e5, 'k');
  if (num >= 1e6 && num < 1e9) return f(num, 1e6, 1e8, 'M');
  if (num >= 1e9 && num < 1e12) return f(num, 1e9, 1e11, 'B');
  return String(Math.round(num * 100) / 100);
}
export function durationCE(d: number): string {
  const h = Math.floor(d / 3600), m = Math.floor(d / 60) % 60, s = Math.floor(d - m * 60 - h * 3600);
  return h > 0 ? `${h}h ${m}m ${s}s` : m > 0 ? `${m}m ${String(s).padStart(2, '0')}s` : `${s}s`;
}
export function fmtPctCE(n: number | null | undefined): string {
  if (typeof n !== 'number' || !isFinite(n)) return '-';
  return Math.abs(n) > 0 && Math.abs(n) < 0.1 ? n.toFixed(2) + '%' : n.toFixed(1).replace(/\.0$/, '') + '%';
}

/* ---------- stats/graph/date-formatter.js ---------- */
const MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const MONTH = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const DOW = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const h12 = (() => { try { return !!new Intl.DateTimeFormat(navigator.language, { hour: 'numeric' }).resolvedOptions().hour12; } catch { return false; } })();
/** CE's graph labels: short for the x axis, long for the tooltip. `iso` is "YYYY-MM-DD[ HH:MM:SS]". */
export function graphDate(iso: string, interval: string, long: boolean, partial = false, showYear = false): string {
  const [d, t = '00:00:00'] = iso.replace('T', ' ').split(' ');
  const [y, mo, da] = d.split('-').map(Number);
  const [hh, mm] = t.split(':').map(Number);
  const dayShort = `${da} ${MON[mo - 1]}${showYear ? ' ' + String(y).slice(2) : ''}`;
  const time = (withMin: boolean) => h12 ? `${hh % 12 || 12}${withMin ? ':' + String(mm).padStart(2, '0') : ''}${hh < 12 ? 'am' : 'pm'}` : `${String(hh).padStart(2, '0')}:${String(mm).padStart(2, '0')}`;
  switch (interval) {
    case 'month': { const f = `${MONTH[mo - 1]} ${y}`; return long && partial ? `Partial of ${f}` : f; }
    case 'week': return long ? (partial ? `Partial week of ${dayShort}` : `Week of ${dayShort}`) : dayShort;
    case 'hour': return time(false);
    case 'minute': return time(true);
    default: return long ? `${DOW[new Date(Date.UTC(y, mo - 1, da)).getUTCDay()]}, ${da} ${MON[mo - 1]}` : dayShort;
  }
}
