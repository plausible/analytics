import { useEffect, useState } from 'preact/hooks';
import { isDark } from '../lib/theme';
import { countryName, fmtNum } from '../lib/format';

// Country outlines pre-projected at build time (Mercator, the same projection and frame as Plausible CE's
// map, from visionscarto-world-atlas 110m), so the dashboard needs no d3 at runtime. Loaded on first use.
type World = { w: number; h: number; c: [string, string][] };
let worldP: Promise<World> | null = null;
const loadWorld = () => (worldP ||= fetch('/world-110m.json').then((r) => r.json()));

function mix(a: string, b: string, t: number) {
  const pa = [1, 3, 5].map((i) => parseInt(a.slice(i, i + 2), 16)), pb = [1, 3, 5].map((i) => parseInt(b.slice(i, i + 2), 16));
  return '#' + pa.map((v, i) => Math.round(v + (pb[i] - v) * t).toString(16).padStart(2, '0')).join('');
}

export function WorldMap({ values, onPick, label = 'visitors' }: { values: Map<string, number>; onPick: (code: string) => void; label?: string }) {
  const [world, setWorld] = useState<World | null>(null);
  const [hover, setHover] = useState<{ code: string; x: number; y: number } | null>(null);
  useEffect(() => { loadWorld().then(setWorld).catch(() => {}); }, []);
  if (!world) return <div style={{ aspectRatio: '475 / 335', width: '100%' }} />;
  const max = Math.max(1, ...values.values());
  const dark = isDark();
  // CE's map colours (stats/locations/map.tsx): a linear scale per theme, grey land, pale borders.
  const [lo, hi] = dark ? ['#2e3954', '#6366f1'] : ['#f5f3ff', '#a78bfa'];
  const empty = dark ? '#323236' : '#fafafa', border = dark ? '#18181b' : '#dae1e7', hl = '#a78bfa';
  const hv = hover ? values.get(hover.code) ?? 0 : 0;
  return <div style={{ position: 'relative' }} onMouseLeave={() => setHover(null)}>
    <svg viewBox={`0 0 ${world.w} ${world.h}`} role="img" aria-label={`World map of ${label} by country`} style={{ width: '100%', height: 'auto', display: 'block' }}>
      {world.c.map(([code, d], i) => {
        const v = values.get(code) ?? 0;
        return <path key={i} d={d} fill={v ? mix(lo, hi, v / max) : empty} stroke={hover?.code === code && code ? hl : border} stroke-width={hover?.code === code ? 2 : 1}
          style={{ cursor: v ? 'pointer' : 'default', transition: 'fill .15s' }}
          onMouseMove={(e) => { const r = (e.currentTarget.ownerSVGElement!.parentNode as HTMLElement).getBoundingClientRect(); setHover({ code, x: e.clientX - r.left, y: e.clientY - r.top }); }}
          onClick={() => { if (v && code) onPick(code); }} />;
      })}
    </svg>
    {hover && hover.code && <div class="absolute z-50 p-2 translate-x-2 translate-y-2 pointer-events-none rounded-md bg-white dark:bg-gray-800 shadow-md ring-1 ring-black/5 text-sm whitespace-nowrap" style={{ left: hover.x, top: hover.y }}>
      <div class="font-semibold text-gray-800 dark:text-gray-100">{countryName(hover.code)}</div>
      <div class="text-gray-600 dark:text-gray-300"><strong class="text-gray-900 dark:text-gray-100">{fmtNum(hv)}</strong> {hv === 1 ? 'Visitor' : 'Visitors'}</div>
    </div>}
  </div>;
}
