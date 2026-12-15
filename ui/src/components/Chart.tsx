import { useEffect, useRef, useState } from 'preact/hooks';
import { isDark } from '../lib/theme';
import { ChangeArrow } from './ce';

export interface Point { label: string; tick?: string; value: number | null; prev?: number | null; prevLabel?: string; partial?: boolean }

/** Chart.js-style "nice" ticks: 0 .. top in at most `max` steps. */
function niceTicks(hi: number, max = 6): number[] {
  if (hi <= 0) hi = 1;
  const raw = hi / max;
  const p = Math.pow(10, Math.floor(Math.log10(raw)));
  const step = ([1, 2, 2.5, 5, 10].find((s) => s * p >= raw) ?? 10) * p;
  const top = Math.ceil(hi / step) * step;
  const out: number[] = [];
  for (let v = 0; v <= top + step / 2; v += step) out.push(Math.round(v * 1e6) / 1e6);
  return out;
}

const MAIN = 'rgb(101,116,205)', HOVER = 'rgb(71,87,193)', CMP = 'rgba(60,70,110,0.2)';

/**
 * CE's main graph (stats/graph/line-graph.js + graph-util.js), drawn as SVG: a 2px indigo line over a
 * fading fill, the incomplete last bucket dashed, a faint previous-period line, y grid lines only, and
 * CE's dark tooltip. `bars` draws the same data as columns instead.
 */
export function Chart({ points, fmt, short, metricLabel, compare, bars, lowerIsBetter, onPick }: {
  points: Point[]; fmt: (v: number) => string; short: (v: number) => string; metricLabel: string; compare: boolean; bars?: boolean; lowerIsBetter?: boolean; onPick?: (i: number) => void;
}) {
  const box = useRef<HTMLDivElement>(null);
  const [w, setW] = useState(0);
  const [hover, setHover] = useState(-1);
  useEffect(() => {
    const el = box.current; if (!el) return;
    const ro = new ResizeObserver(() => setW(el.clientWidth)); ro.observe(el); setW(el.clientWidth);
    return () => ro.disconnect();
  }, []);
  const dark = isDark();
  const H = 368, padT = 8, padB = 26;
  const n = points.length;
  const vals = points.map((p) => p.value ?? 0);
  const prevs = compare ? points.map((p) => p.prev ?? 0) : [];
  const ticks = niceTicks(Math.max(1, ...vals, ...prevs));
  const top = ticks[ticks.length - 1];
  const font = 12;
  const labelW = Math.max(...ticks.map((t) => short(t).length)) * 7 + 10;
  const x0 = labelW, x1 = Math.max(x0 + 10, w - 4);
  const plotH = H - padT - padB;
  const Y = (v: number) => padT + plotH - (v / top) * plotH;
  const slot = (x1 - x0) / Math.max(1, bars ? n : n - 1);
  const X = (i: number) => bars ? x0 + slot * (i + 0.5) : n <= 1 ? (x0 + x1) / 2 : x0 + slot * i;
  const tickColor = dark ? 'rgb(161,161,170)' : '#666';
  const gridColor = dark ? 'rgba(39,39,42,0.75)' : 'rgb(236,236,238)';

  // Line paths: the complete part solid, the last (current, incomplete) bucket dashed, like CE's present_index.
  const partialFrom = points.findIndex((p) => p.partial);
  const path = (arr: (number | null)[], from = 0, to = arr.length - 1) => {
    let d = '', pen = false;
    for (let i = from; i <= to; i++) { const v = arr[i]; if (v == null) { pen = false; continue; } d += (pen ? 'L' : 'M') + X(i).toFixed(1) + ' ' + Y(v).toFixed(1); pen = true; }
    return d;
  };
  const main = points.map((p) => p.value);
  const solidTo = partialFrom > 0 ? partialFrom - 1 : n - 1;
  const solid = path(main, 0, solidTo);
  const dashed = partialFrom > 0 ? path(main, partialFrom - 1, n - 1) : '';
  const lastI = (() => { let i = n - 1; while (i > 0 && main[i] == null) i--; return i; })();
  const area = solid ? `${path(main, 0, lastI)} L${X(lastI)} ${Y(0)} L${X(0)} ${Y(0)} Z` : '';
  const cmpLine = compare ? path(points.map((p) => p.prev ?? null)) : '';

  const maxTicks = w < 720 ? 5 : 8;
  const every = Math.max(1, Math.ceil(n / maxTicks));
  const onMove = (e: MouseEvent) => {
    const r = box.current!.getBoundingClientRect(); const x = e.clientX - r.left;
    const i = bars ? Math.floor((x - x0) / slot) : Math.round((x - x0) / slot);
    setHover(Math.max(0, Math.min(n - 1, i)));
  };
  const cur = hover >= 0 ? points[hover] : null;
  const change = cur && compare && cur.prev ? ((cur.value ?? 0) - cur.prev) / cur.prev * 100 : null;
  const hx = hover >= 0 ? X(hover) : 0;
  const barW = Math.max(1, Math.min(48, slot * (compare ? 0.38 : 0.7)));

  return <div ref={box} class="relative h-96 print:h-auto print:pb-8 w-full z-0">
    {w > 0 && <svg width={w} height={H} class="mt-4 select-none block" role="img" aria-label={`${metricLabel} graph`}
      style={{ cursor: onPick && hover >= 0 ? 'pointer' : 'default' }} onMouseMove={onMove} onMouseLeave={() => setHover(-1)} onClick={() => { if (hover >= 0 && onPick) onPick(hover); }}>
      <defs><linearGradient id="pl-g" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="300"><stop offset="0" stop-color="rgba(101,116,205,0.2)" /><stop offset="1" stop-color="rgba(101,116,205,0)" /></linearGradient>
        <linearGradient id="pl-gp" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="300"><stop offset="0" stop-color="rgba(101,116,205,0.075)" /><stop offset="1" stop-color="rgba(101,116,205,0)" /></linearGradient></defs>
      {ticks.map((t) => <g key={t}>
        <line x1={x0} x2={x1} y1={Math.round(Y(t)) + 0.5} y2={Math.round(Y(t)) + 0.5} stroke={gridColor} />
        <text x={x0 - 8} y={Y(t) + 4} text-anchor="end" font-size={font} fill={tickColor}>{short(t)}</text>
      </g>)}
      {points.map((p, i) => i % every === 0 && <text key={i} x={X(i)} y={H - 6} text-anchor="middle" font-size={font} fill={tickColor}>{p.tick ?? p.label}</text>)}
      {bars ? points.map((p, i) => <g key={i}>
        {compare && p.prev != null && <rect x={X(i) - barW - 1} y={Y(p.prev)} width={barW} height={Y(0) - Y(p.prev)} rx="2" fill={dark ? 'rgba(161,161,170,0.35)' : 'rgba(60,70,110,0.2)'} />}
        {p.value != null && <rect x={compare ? X(i) + 1 : X(i) - barW / 2} y={Y(p.value)} width={barW} height={Math.max(0, Y(0) - Y(p.value))} rx="2"
          fill={hover === i ? HOVER : MAIN} fill-opacity={p.partial ? 0.55 : 1} />}
      </g>) : <>
        {compare && cmpLine && <><path d={`${cmpLine} L${X(n - 1)} ${Y(0)} L${X(0)} ${Y(0)} Z`} fill="url(#pl-gp)" /><path d={cmpLine} fill="none" stroke={CMP} stroke-width="2" /></>}
        {area && <path d={area} fill="url(#pl-g)" />}
        {solid && <path d={solid} fill="none" stroke={MAIN} stroke-width="2" stroke-linejoin="round" />}
        {dashed && <path d={dashed} fill="none" stroke={MAIN} stroke-width="2" stroke-dasharray="3 3" />}
        {cur && cur.value != null && <circle cx={hx} cy={Y(cur.value)} r="3" fill={HOVER} />}
        {cur && compare && cur.prev != null && <circle cx={hx} cy={Y(cur.prev)} r="3" fill="rgb(60,70,110)" />}
      </>}
    </svg>}
    {cur && <div class={`absolute text-sm font-normal py-3 px-4 pointer-events-none rounded-md z-[100] min-w-[180px] ${dark ? 'bg-gray-950' : 'bg-gray-800'}`}
      style={{ top: 30, ...(hx > w * 0.66 ? { right: w - hx + 16 } : { left: hx + 16 }) }}>
      <aside class="text-gray-100 flex flex-col gap-1.5">
        <div class="flex justify-between items-center">
          <span class="font-semibold mr-4 text-xs uppercase">{metricLabel}</span>
          {change != null && isFinite(change) && <div class="inline-flex items-center space-x-1"><ChangeArrow change={change} invert={lowerIsBetter} /></div>}
        </div>
        <div class="flex flex-col">
          <div class="flex flex-row justify-between items-center text-sm">
            <span class="flex items-center mr-4"><div class="size-2 mr-2 rounded-full" style={{ backgroundColor: MAIN }} /><span>{cur.label}</span></span>
            <span class="font-bold">{cur.value == null ? '-' : fmt(cur.value)}</span>
          </div>
          {compare && cur.prevLabel && <div class="flex flex-row justify-between items-center text-sm">
            <span class="flex items-center mr-4"><div class="size-2 mr-2 rounded-full bg-gray-500" /><span>{cur.prevLabel}</span></span>
            <span class="font-bold">{cur.prev == null ? '-' : fmt(cur.prev)}</span>
          </div>}
        </div>
        {onPick && <><hr class="border-gray-600 dark:border-gray-800 my-1" /><span class="text-gray-300 dark:text-gray-400 text-xs">Click to view day</span></>}
      </aside>
    </div>}
  </div>;
}

export function Sparkline({ values, height = 56, area = true }: { values: number[]; height?: number; area?: boolean }) {
  if (!values.length) return <div style={{ height }} />;
  const mx = Math.max(1, ...values) * 1.08, n = values.length;
  const d = values.map((v, i) => (i ? 'L' : 'M') + ((i / Math.max(1, n - 1)) * 240).toFixed(1) + ' ' + (56 - (v / mx) * 52).toFixed(1)).join(' ');
  return <svg viewBox="0 0 240 56" preserveAspectRatio="none" aria-hidden="true" style={{ width: '100%', height }}>
    {area && <path d={d + ' L240 56 L0 56 Z'} fill="rgba(101,116,205,0.15)" />}
    <path d={d} fill="none" stroke={MAIN} stroke-width="2" stroke-linejoin="round" vector-effect="non-scaling-stroke" />
  </svg>;
}
