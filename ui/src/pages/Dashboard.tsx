import { useEffect, useMemo, useRef, useState } from 'preact/hooks';
import { Fragment, type ComponentChildren } from 'preact';
import { ChevronDownIcon, XMarkIcon } from '@heroicons/react/20/solid';
import { MagnifyingGlassIcon, ArrowLeftIcon, BarsArrowUpIcon, ChartBarIcon, Cog8ToothIcon, PresentationChartLineIcon } from '@heroicons/react/24/outline';
import { segments as segmentsApi, share, sites as sitesApi, stats, type Comparison, type CompareMode, type Segment, type Metric, type Site, type StatsQuery } from '../lib/api';
import { navigate, Link, useLocation } from '../lib/router';
import { countryName, fmtDate, fmtDuration, fmtNum, fmtPct } from '../lib/format';
import { useInterval, useOutsideClose, useResource } from '../lib/hooks';
import { DIMENSIONS, dimLabel, filtersParam, parseFilters, nowIn, type Filter } from '../lib/query';
import { DEFAULT_PERIOD, INTERVAL_LABEL, PERIODS, PERIOD_GROUPS, PERIOD_ITEMS, defaultInterval, intervalsFor, isActive, periodTitle, shiftDate, todayIso, type Period } from '../lib/periods';
import { getPref, setPref } from '../lib/prefs';
import { WorldMap } from '../components/WorldMap';
import { Chart, type Point } from '../components/Chart';
import { Dialog, ErrorNote, Logo, Field, Icon, Skeleton, TopBar, Footer, toast } from '../components/ui';
import { BAR, BrowserIcon, ChangeArrow, DateMenuChevron, DropdownTabButton, Flag, KeybindHint, ListReport, Loading, MenuSeparator, MoreLink, NoData, OsIcon, ReportTitle, ScreenIcon, SourceFavicon, graphDate, durationCE, fmtPctCE, shortNum, TabButton, TabWrapper, cx, datemenuButton, popover, reportCard, usePopover, type ListCol } from '../components/ce';
import { Conversions } from './Conversions';

interface MetricDef { key: Metric; label: string; fmt: (v: number) => string; short: (v: number) => string; lowerIsBetter?: boolean }
// CE's top stats: names, and its short (top stat, y axis) and long (tooltip) formatters.
export const METRICS: MetricDef[] = [
  { key: 'visitors', label: 'Unique visitors', fmt: fmtNum, short: shortNum },
  { key: 'visits', label: 'Total visits', fmt: fmtNum, short: shortNum },
  { key: 'pageviews', label: 'Total pageviews', fmt: fmtNum, short: shortNum },
  { key: 'views_per_visit', label: 'Views per visit', fmt: (v) => String(Math.round(v * 100) / 100), short: (v) => String(Math.round(v * 100) / 100) },
  { key: 'bounce_rate', label: 'Bounce rate', fmt: fmtPctCE, short: fmtPctCE, lowerIsBetter: true },
  { key: 'visit_duration', label: 'Visit duration', fmt: durationCE, short: durationCE },
];

export interface DashCtx { domain: string; q: StatsQuery; range: Period; filters: Filter[]; canEdit: boolean; segments: Segment[]; refreshSegments: () => void; addFilter: (f: Filter, label?: string) => void; total: number; shared: boolean }

export function Dashboard({ domain, initials, shared }: { domain: string; initials?: string; shared?: boolean }) {
  const { search } = useLocation();
  const authToken = search.get('auth') || undefined;
  const site = useResource<Site & { password_required?: boolean; slug?: string }>(() => shared
    ? share.get(domain, authToken || '').then((s) => ({ domain: s.domain, timezone: s.timezone, public: s.public, role: 'viewer', password_required: s.password_required, slug: s.shared_link?.slug || authToken } as Site & { password_required?: boolean; slug?: string }))
    : sitesApi.get(domain), [domain]);
  const tz = site.data?.timezone || 'UTC';
  const today = todayIso(tz);
  // Period, comparison, interval and graph metric: the URL wins, then what this browser last used on this
  // site (CE's localStorage keys), then CE's defaults (last 28 days, no comparison).
  const urlPeriod = search.get('period') as Period | null;
  const storedPeriod = getPref('period', domain) as Period | null;
  const range: Period = urlPeriod && PERIODS.includes(urlPeriod) ? urlPeriod
    : storedPeriod && PERIODS.includes(storedPeriod) && storedPeriod !== 'custom' && storedPeriod !== 'realtime' ? storedPeriod : DEFAULT_PERIOD;
  const date = (range === 'day' || range === 'month' || range === 'year' || range === 'custom') ? search.get('date') || undefined : undefined;
  const custom = range === 'custom' ? date?.split(',') as [string, string] | undefined : undefined;
  const filters = parseFilters(search.get('f'));
  const cmpParam = search.get('compare') ?? getPref('comparison_mode', domain) ?? 'off';
  const cmpMode: CompareMode = cmpParam === 'year_over_year' || cmpParam === 'custom' ? cmpParam : 'previous_period';
  const cmpFrom = search.get('compare_from') || undefined, cmpTo = search.get('compare_to') || undefined;
  const canCompare = range !== 'realtime' && range !== 'all';
  const compare = cmpParam !== 'off' && canCompare && (cmpMode !== 'custom' || !!(cmpFrom && cmpTo));
  const matchDow = (search.get('match_dow') ?? getPref('comparison_match_day_of_week', domain) ?? 'true') !== 'false';
  const cmp: Comparison | null = compare ? { mode: cmpMode, from: cmpFrom, to: cmpTo, matchDow } : null;
  const cmpLabel = cmpMode === 'year_over_year' ? 'Last year' : cmpMode === 'custom' ? 'Comparison' : 'Previous period';
  const withImported = search.get('imported') !== 'off';
  const ivs = intervalsFor(range, date);
  const urlIv = search.get('interval'), storedIv = getPref(`interval__${range}`, domain);
  const interval = urlIv && ivs.includes(urlIv) ? urlIv : storedIv && ivs.includes(storedIv) ? storedIv : ivs.includes(defaultInterval(range, date)) ? defaultInterval(range, date) : ivs[0];
  const [metric, setMetricState] = useState<Metric>(() => { const m = getPref('metric', domain) as Metric | null; return m && METRICS.some((x) => x.key === m) ? m : 'visitors'; });
  const setMetric = (m: Metric) => { setMetricState(m); setPref('metric', domain, m); };
  // Optional bar chart (not in CE), remembered per site like the other graph choices.
  const [graphBars, setGraphBarsState] = useState(() => getPref('graph_type', domain) === 'bar');
  const setGraphBars = (b: boolean) => { setGraphBarsState(b); setPref('graph_type', domain, b ? 'bar' : 'line'); };
  // Remember what the URL says, like CE's useSaveTimePreferencesToStorage.
  useEffect(() => { if (urlPeriod && PERIODS.includes(urlPeriod) && urlPeriod !== 'custom' && urlPeriod !== 'realtime') setPref('period', domain, urlPeriod); }, [urlPeriod, domain]);
  useEffect(() => { const c = search.get('compare'); if (c && c !== 'custom' && ['off', 'previous_period', 'year_over_year'].includes(c)) setPref('comparison_mode', domain, c); }, [search.get('compare'), domain]);
  useEffect(() => { const m = search.get('match_dow'); if (m === 'true' || m === 'false') setPref('comparison_match_day_of_week', domain, m); }, [search.get('match_dow'), domain]);

  const setParam = (patch: Record<string, string | null>) => {
    const p = new URLSearchParams(location.search);
    Object.entries(patch).forEach(([k, v]) => (v == null ? p.delete(k) : p.set(k, v)));
    const s = p.toString(); navigate(location.pathname + (s ? '?' + s : ''));
  };
  // City and region rows carry ids; filter by name instead (the server accepts visit:city_name / visit:region_name) so chips read well.
  const addFilter = (f: Filter, label?: string) => {
    if (label && (f.key === 'visit:city' || f.key === 'visit:region')) f = { ...f, key: f.key + '_name', value: label };
    const base = f.key.replace(/_name$/, '');
    setParam({ f: filtersParam(filters.filter((x) => x.key.replace(/_name$/, '') !== base).concat([f])) });
  };
  const removeFilter = (i: number) => { const fs = filters.filter((_, j) => j !== i); setParam({ f: fs.length ? filtersParam(fs) : null }); };

  const q: StatsQuery = {
    site_id: domain, auth: authToken, filters: filters.length ? filtersParam(filters) : undefined, with_imported: withImported || undefined,
    period: range, date,
  };
  const qKey = JSON.stringify(q);

  const cmpKey = JSON.stringify(cmp);
  // CE always shows the change against the previous period under each top stat.
  const aggRes = useResource(() => stats.aggregate(q, METRICS.map((m) => m.key), cmp ?? (canCompare ? { mode: 'previous_period', matchDow } : null)), [qKey, cmpKey]);
  const agg = { ...aggRes, data: aggRes.data?.results };
  // The server says which window it compared against; the dashed line uses the same one.
  const cmpWin = compare ? aggRes.data?.comparison : null;
  const curRes = useResource(() => stats.timeseriesMeta(q, metric, interval), [qKey, metric, interval]);
  const curSeries = { data: curRes.data?.results, error: curRes.error };
  // Imported data is stored per day, so hourly and minute graphs can't show it (same as CE).
  const importedSkipped = !!curRes.data?.warning;
  const prevSeries = useResource(() => cmpWin ? stats.timeseries({ ...q, period: 'custom', date: `${cmpWin.from},${cmpWin.to}` }, metric, interval).catch(() => []) : Promise.resolve([]),
    [qKey, metric, interval, cmpWin?.from, cmpWin?.to]);
  const isRealtime = range === 'realtime';
  const series = useMemo((): { data?: Point[]; error?: Error | null } => {
    const cur = curSeries.data; if (!cur) return { error: curSeries.error };
    const prev = compare ? prevSeries.data || [] : [];
    const now = nowIn(tz);
    const iv = interval === 'date' ? 'day' : interval;
    const multiYear = cur.length > 1 && String(cur[0].date).slice(0, 4) !== String(cur[cur.length - 1].date).slice(0, 4);
    // Hourly buckets over several days carry the day too, as CE does.
    const tick = (d: string) => iv === 'hour' && range !== 'day' ? `${graphDate(d, 'day', false)}, ${graphDate(d, 'hour', false)}` : graphDate(d, iv, false, false, multiYear);
    const label = (d: string, partial: boolean) => iv === 'hour' && range !== 'day' ? `${graphDate(d, 'day', true)}, ${graphDate(d, 'hour', true)}` : graphDate(d, iv, true, partial, multiYear);
    // Periods that run up to now (CE's present_index): today, this month/year, the rolling month ranges.
    const containsNow = ((range === 'day' || range === 'month' || range === 'year') && (!date || date >= today.slice(0, range === 'day' ? 10 : range === 'month' ? 7 : 4))) || range === '6mo' || range === '12mo' || range === 'all';
    return { data: cur.map((r, i) => {
      const d = String(r.date);
      // The bucket that contains "now" is still filling up: CE draws it dashed.
      const next = cur[i + 1] ? String(cur[i + 1].date) : null;
      const partial = containsNow && d <= now && (!next || next > now);
      return {
        label: label(d, partial), tick: tick(d), partial,
        // Buckets that start in the future have no data yet: leave a gap instead of a drop to zero.
        value: r[metric] == null || d > now ? null : Number(r[metric]),
        prev: prev[i] && prev[i][metric] != null ? Number(prev[i][metric]) : null,
        prevLabel: prev[i] ? label(String(prev[i].date), false) : '',
      };
    }) };
  }, [curRes.data, curRes.error, prevSeries.data, compare]);
  const [cmpCustomOpen, setCmpCustomOpen] = useState(false);
  const cmpCtl: CompareCtl = { enabled: compare, mode: cmpMode, matchDow, label: cmpLabel, can: canCompare,
    set: (m) => m === 'custom' ? setCmpCustomOpen(true) : setParam({ compare: m, compare_from: null, compare_to: null }),
    toggleDow: () => setParam({ match_dow: matchDow ? 'false' : 'true' }) };
  const setInterval_ = (iv: string) => { setPref(`interval__${range}`, domain, iv); setParam({ interval: iv }); };
  const choose = (period: Period, d?: string | null) => setParam({ period, date: d || null, interval: null });
  const shift = (dir: -1 | 1) => { const n = shiftDate(range, date, dir, today); if (n !== null) setParam({ date: n || null }); };

  const [live, setLive] = useState<number | null>(null);
  const pollLive = () => stats.realtime(domain, authToken).then(setLive).catch(() => {});
  useEffect(() => { pollLive(); }, [domain]);
  useInterval(pollLive, 30000);
  useEffect(() => { document.title = `${domain} · Oxide Analytics`; }, [domain]);

  const m = METRICS.find((x) => x.key === metric)!;
  const total = Number(agg.data?.visitors?.value ?? 0);
  const segs = useResource(() => shared ? Promise.resolve([] as Segment[]) : segmentsApi.list(domain).catch(() => [] as Segment[]), [domain]);
  const ctx: DashCtx = { domain, q, range, filters, canEdit: !!site.data && site.data.role !== 'viewer' && site.data.role !== 'billing', segments: segs.data || [], refreshSegments: segs.refresh, addFilter, total, shared: !!shared };
  const segName = (id: string) => (segs.data || []).find((x) => String(x.id) === id)?.name || `#${id}`;
  const rangeTitle = periodTitle(range, date, today);
  const [customOpen, setCustomOpen] = useState(false);
  // CE's keyboard shortcuts: period letters, ← → to step, X compare, C custom range, I interval, Esc clears filters.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.metaKey || e.ctrlKey || e.altKey || e.defaultPrevented) return;
      const t = e.target as HTMLElement;
      if (t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.tagName === 'SELECT' || t.isContentEditable)) return;
      if (document.querySelector('.overlay')) return;
      const k = e.key.length === 1 ? e.key.toUpperCase() : e.key;
      if (k === 'Escape') { if (filters.length) setParam({ f: null }); return; }
      if (k === 'ArrowLeft' || k === 'ArrowRight') { shift(k === 'ArrowLeft' ? -1 : 1); return; }
      if (k === 'X') { if (canCompare) setParam({ compare: compare ? 'off' : 'previous_period', compare_from: null, compare_to: null }); return; }
      if (k === 'C') { setCustomOpen(true); return; }
      if (k === 'I') { if (ivs.length > 1) setInterval_(ivs[(ivs.indexOf(interval) + 1) % ivs.length]); return; }
      const it = PERIOD_ITEMS.find((x) => x.key === k);
      if (it) choose(it.period, it.date?.(today));
    };
    document.addEventListener('keyup', onKey);
    return () => document.removeEventListener('keyup', onKey);
  });
  if (shared && site.data?.password_required) return <Unlock domain={domain} slug={site.data.slug || ''} onDone={site.refresh} />;

  const filterText = (f: Filter) => f.key === 'segment' ? <>Segment <b>{f.value.split('|').map(segName).join(', ')}</b></>
    : <>{dimLabel(f.key)} {f.op === '==' ? 'is' : 'is not'} <b>{f.key === 'visit:country' ? countryName(f.value) : f.value}</b></>;
  return <div class="flex flex-col min-h-screen bg-gray-50 dark:bg-gray-950">
    <TopBar initials={shared ? undefined : initials} />
    <main class="flex-1">
      <div class="container print:max-w-full">
        <div class="pt-6" />
        <ErrorNote error={site.error} />
        <div class="mb-16">
          <StickyBar>
            <div class="flex items-center w-full gap-x-2">
              <div class="flex items-center gap-x-4 shrink-0">
                {shared ? <span class="flex items-center h-9 font-bold dark:text-gray-100"><SourceFavicon name={domain} class="block h-4 w-4 mx-1" />{domain}</span> : <SiteSwitcher domain={domain} />}
                {!isRealtime && filters.length === 0 && live != null && <button onClick={() => setParam({ period: 'realtime', date: null, interval: null })} title="Click to view realtime dashboard"
                  class="h-9 flex items-center text-xs md:text-sm font-bold text-gray-500 dark:text-gray-300">
                  <svg class="inline-block w-2 mr-1 text-green-500 fill-current" viewBox="0 0 16 16" xmlns="http://www.w3.org/2000/svg"><circle cx="8" cy="8" r="8" /></svg>
                  <div class="inline-block">{live}<span class="hidden lg:inline"> current visitor{live === 1 ? '' : 's'}</span></div>
                </button>}
              </div>
              <div class="flex w-full min-w-0 overflow-hidden">
                <div class="flex flex-row p-1 gap-x-2 min-w-0 -m-1 overflow-x-auto [scrollbar-width:none]">
                  {filters.map((f, i) => <div key={i} class="flex h-9 shadow rounded bg-white dark:bg-gray-800 text-gray-700 dark:text-gray-300 text-sm items-center shrink-0">
                    <span class="flex w-full h-full items-center py-2 pl-3"><span class="inline-block max-w-2xs md:max-w-xs truncate">{filterText(f)}</span></span>
                    <button title="Remove filter" aria-label={`Remove filter ${dimLabel(f.key)}`} class="flex items-center h-full px-2 mr-1 cursor-pointer hover:text-indigo-700 dark:hover:text-indigo-500" onClick={() => removeFilter(i)}><XMarkIcon className="w-4 h-4" /></button>
                  </div>)}
                  {filters.length > 1 && <button class="flex h-9 items-center px-3 text-sm font-medium text-gray-500 hover:text-indigo-700 dark:text-gray-400 dark:hover:text-indigo-500 shrink-0" onClick={() => setParam({ f: null })}>Clear all</button>}
                </div>
              </div>
              <div class="flex gap-x-2 md:gap-x-4 shrink-0">
                <FilterMenu ctx={ctx} />
                <div class="flex shrink-0">
                  {(range === 'day' || range === 'month' || range === 'year') && <MovePeriodArrows class={compare ? 'hidden md:flex' : ''} canBack={shiftDate(range, date, -1, today) !== null} canFwd={shiftDate(range, date, 1, today) !== null} onShift={shift} />}
                  <PeriodMenu range={range} date={date} today={today} title={rangeTitle} cmp={cmpCtl} onPick={choose} onCustom={() => setCustomOpen(true)} />
                  {compare && <><div class="my-auto px-1 text-sm font-medium text-gray-800 dark:text-gray-200"><span class="px-1">vs.</span></div><CompareMenu c={cmpCtl} /></>}
                </div>
              </div>
            </div>
          </StickyBar>
          {cmpCustomOpen && <CustomRange title="Compare with" initial={cmpFrom && cmpTo ? [cmpFrom, cmpTo] : undefined} onClose={() => setCmpCustomOpen(false)} onApply={(a, b) => { setCmpCustomOpen(false); setParam({ compare: 'custom', compare_from: a, compare_to: b }); }} />}
          {customOpen && <CustomRange initial={custom} onClose={() => setCustomOpen(false)} onApply={(a, b) => { setCustomOpen(false); setParam({ period: 'custom', date: `${a},${b}`, interval: null }); }} />}

          {/* stats/graph/visitor-graph.js */}
          <div class="relative w-full mt-2 bg-white rounded-md shadow dark:bg-gray-900">
            <div class="flex flex-wrap">
              {METRICS.map((d, index) => {
                const v = agg.data?.[d.key]; const ch = v?.change; const selected = metric === d.key;
                const name = isRealtime && d.key === 'visitors' ? 'Unique visitors (last 30 min)' : isRealtime && d.key === 'pageviews' ? 'Pageviews (last 30 min)' : d.label;
                const [main, extra] = name.split(/(\(.+\))/g);
                return <button key={d.key} onClick={() => setMetric(d.key)} aria-pressed={selected}
                  class={cx('px-4 md:px-6 w-1/2 my-4 lg:w-auto group select-none cursor-pointer text-left', index > 0 && 'lg:border-l border-gray-300 dark:border-gray-700', index % 2 === 0 && 'border-r lg:border-r-0')}>
                  <div class={cx('text-xs font-bold tracking-wide text-gray-500 uppercase dark:text-gray-400 whitespace-nowrap flex w-fit border-b',
                    selected ? 'text-indigo-600 dark:text-indigo-500 border-indigo-600 dark:border-indigo-500' : 'group-hover:text-indigo-700 dark:group-hover:text-indigo-500 border-transparent')}>
                    {main}{extra && <span class="hidden sm:inline-block ml-1">{extra}</span>}
                  </div>
                  <div class="my-1 space-y-2">
                    <div>
                      <span class="flex items-center justify-between whitespace-nowrap">
                        <p class="font-bold text-xl dark:text-gray-100 m-0">{agg.loading && !agg.data ? '…' : v ? d.short(Number(v.value)) : '-'}</p>
                        {!compare && ch != null && !isRealtime && <ChangeArrow change={ch} invert={d.lowerIsBetter} class="pl-2 text-xs dark:text-gray-100" suffix={d.key === 'bounce_rate' ? '' : '%'} />}
                      </span>
                      {compare && <p class="text-xs dark:text-gray-100 m-0">{rangeTitle}</p>}
                    </div>
                    {compare && <div>
                      <p class="font-bold text-xl text-gray-500 dark:text-gray-400 m-0">{v?.comparison_value != null ? d.short(Number(v.comparison_value)) : '-'}</p>
                      <p class="text-xs text-gray-500 dark:text-gray-400 m-0">{cmpWin ? `${fmtDate(cmpWin.from, 'day')} - ${fmtDate(cmpWin.to, 'day')}` : cmpLabel}</p>
                    </div>}
                  </div>
                </button>;
              })}
            </div>
            <div class="relative px-2">
              <div class="absolute right-4 -top-8 py-1 flex items-center gap-x-4">
                {importedSkipped && <span title="Interval is too short to graph imported data" class="text-gray-500 dark:text-gray-400"><Icon name="info" size={16} /></span>}
                {!isRealtime && <a href={`/${encodeURIComponent(domain)}/export${qsOf({ period: q.period, date: q.date, filters: q.filters, with_imported: q.with_imported ? 'true' : undefined, auth: q.auth })}`} download title="Click to export stats" aria-label="Export stats"
                  class="text-gray-700 dark:text-gray-300 hover:text-indigo-600 dark:hover:text-indigo-600"><svg class="feather block h-4 w-4" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" /><polyline points="7 10 12 15 17 10" /><line x1="12" y1="15" x2="12" y2="3" /></svg></a>}
                {site.data?.has_imported_data && !isRealtime && <button onClick={() => setParam({ imported: withImported ? 'off' : null })} title={withImported ? 'Stop showing imported data' : 'Show imported data'} aria-pressed={withImported}
                  class={cx('flex items-center justify-center', withImported ? 'text-gray-700 dark:text-gray-300' : 'text-gray-400 dark:text-gray-600')}><BarsArrowUpIcon className="size-4" /></button>}
                <button onClick={() => setGraphBars(!graphBars)} title={graphBars ? 'Show as a line graph' : 'Show as a bar chart'} aria-pressed={graphBars}
                  class={cx('flex items-center justify-center hover:text-indigo-600', graphBars ? 'text-indigo-600 dark:text-indigo-500' : 'text-gray-700 dark:text-gray-300')}>
                  {graphBars ? <PresentationChartLineIcon className="size-4" /> : <ChartBarIcon className="size-4" />}</button>
                {ivs.length > 1 && <IntervalPicker ivs={ivs} interval={interval} onPick={setInterval_} />}
              </div>
              <ErrorNote error={series.error || agg.error} />
              {series.data ? <Chart points={series.data} fmt={m.fmt} short={m.short} metricLabel={m.label} compare={compare} bars={graphBars} lowerIsBetter={m.lowerIsBetter}
                onPick={interval === 'date' || interval === 'month' ? (i) => { const r = curRes.data?.results[i]; if (r) choose(interval === 'month' ? 'month' : 'day', String(r.date).slice(0, 10)); } : undefined} />
                : <div class="relative h-96 w-full flex items-center justify-center"><div class="loading"><div /></div></div>}
            </div>
          </div>

          <div class="w-full md:flex">
            <Panel ctx={ctx} store="sourceTab" color={BAR.sources} resolve={resolveSources}
              tabs={[['visit:channel', 'Channels', 'Channel', 'Top channels'], ['visit:source', 'Sources', 'Source', 'Top sources'], ['utm', 'Campaigns', 'Campaign', 'UTM campaigns']]} />
            <Panel ctx={ctx} store="pageTab" color={BAR.pages}
              tabs={[['event:page', 'Top pages', 'Page', 'Top pages'], ['visit:entry_page', 'Entry pages', 'Entry page', 'Entry pages'], ['visit:exit_page', 'Exit pages', 'Exit page', 'Exit pages']]} />
          </div>
          <div class="w-full md:flex">
            <Locations ctx={ctx} />
            <Panel ctx={ctx} store="deviceTab" color={BAR.devices} resolve={resolveDevices} title="Devices"
              tabs={[['visit:browser', 'Browser', 'Browser', 'Devices'], ['visit:os', 'OS', 'Operating system', 'Devices'], ['visit:device', 'Size', 'Screen size', 'Devices']]} />
          </div>
          <Conversions ctx={ctx} />
        </div>
      </div>
    </main>
    <Footer />
  </div>;
}

/** CE's TopBarStickyWrapper: sticks to the top with a full-width shadow once scrolled past. */
function StickyBar({ children }: { children: ComponentChildren }) {
  const sentinel = useRef<HTMLDivElement>(null);
  const [stuck, setStuck] = useState(false);
  useEffect(() => {
    const el = sentinel.current; if (!el) return;
    const io = new IntersectionObserver(([e]) => setStuck(!e.isIntersecting), { threshold: 0 });
    io.observe(el); return () => io.disconnect();
  }, []);
  return <>
    <div id="stats-container-top" ref={sentinel} />
    <div class={cx('relative top-0 py-2 sm:py-3 z-10', stuck && 'sticky fullwidth-shadow bg-gray-50 dark:bg-gray-950')}>{children}</div>
  </>;
}

function MovePeriodArrows({ canBack, canFwd, onShift, class: c }: { canBack: boolean; canFwd: boolean; onShift: (d: -1 | 1) => void; class?: string }) {
  const shared = 'flex items-center px-1 sm:px-2 dark:text-gray-100 transition-colors duration-150';
  const st = (ok: boolean) => ok ? 'hover:bg-gray-100 dark:hover:bg-gray-700' : 'bg-gray-200 dark:bg-gray-850 cursor-not-allowed';
  const arrow = (dir: 'left' | 'right', ok: boolean) => <svg class={cx('feather size-4', ok ? 'text-gray-700 dark:text-gray-300' : 'text-gray-400 dark:text-gray-600')} xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
    {dir === 'left' ? <polyline points="15 18 9 12 15 6" /> : <polyline points="9 18 15 12 9 6" />}</svg>;
  return <div class={cx('flex rounded shadow bg-white mr-2 sm:mr-4 cursor-pointer focus:z-10 dark:bg-gray-750', c)}>
    <button aria-label="Previous period" title="Previous period (←)" disabled={!canBack} class={cx(shared, 'rounded-l border-gray-300 dark:border-gray-500 focus:z-10', st(canBack))} onClick={() => onShift(-1)}>{arrow('left', canBack)}</button>
    <button aria-label="Next period" title="Next period (→)" disabled={!canFwd} class={cx(shared, 'rounded-r', st(canFwd))} onClick={() => onShift(1)}>{arrow('right', canFwd)}</button>
  </div>;
}

function IntervalPicker({ ivs, interval, onPick }: { ivs: string[]; interval: string; onPick: (iv: string) => void }) {
  const p = usePopover();
  return <div ref={p.ref} class="relative inline-block">
    <button class={cx(popover.toggle.linkLike, 'rounded-sm text-sm flex items-center')} aria-haspopup="menu" aria-expanded={p.open} onClick={p.toggle} title="Interval (I)">
      {INTERVAL_LABEL[interval]}<ChevronDownIcon className="ml-1 h-4 w-4" aria-hidden="true" />
    </button>
    {p.open && <div class={cx(popover.transition.right, 'mt-2')}><div class={cx(popover.panel, 'w-36')} role="menu">
      {ivs.map((iv) => <button key={iv} role="menuitemradio" aria-checked={iv === interval} data-selected={iv === interval} class={cx(popover.item, 'w-full text-left')} onClick={() => { onPick(iv); p.close(); }}>{INTERVAL_LABEL[iv]}</button>)}
    </div></div>}
  </div>;
}

function SiteSwitcher({ domain }: { domain: string }) {
  const p = usePopover();
  const list = useResource(() => p.open ? sitesApi.list() : Promise.resolve(undefined), [p.open]);
  const linkBtn = 'flex-1 flex items-center justify-center px-3 py-2 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-700';
  return <div ref={p.ref} class="md:relative">
    <button class="flex items-center rounded h-9 leading-5 font-bold dark:text-gray-100 hover:bg-gray-100 dark:hover:bg-gray-800" title={domain} aria-expanded={p.open} aria-haspopup="menu" onClick={p.toggle}>
      <SourceFavicon name={domain} class="block h-4 w-4 mx-1" />
      <span class="truncate hidden sm:block sm:mr-1 lg:mr-0">{domain}</span>
      <ChevronDownIcon className="hidden lg:block h-5 w-5 ml-2 dark:text-gray-100" />
    </button>
    {p.open && <div class={cx(popover.transition.fullwidth, 'mt-2 md:w-80 md:right-auto md:origin-top-left')}>
      <div class={popover.panel} role="menu">
        <div class="flex">
          <Link class={linkBtn} href="/sites" onClick={p.close}><ArrowLeftIcon className="size-4 mr-1.5" />All sites</Link>
          <Link class={linkBtn} href={`/${encodeURIComponent(domain)}/settings/general`} onClick={p.close}><Cog8ToothIcon className="size-4 mr-1.5" />Site settings</Link>
        </div>
        <MenuSeparator />
        {!list.data ? <div class="px-3 py-2"><div class="loading sm"><div /></div></div>
          : list.data.map((s, i) => <Link key={s.domain} role="menuitem" data-selected={s.domain === domain} class={popover.item} href={`/${encodeURIComponent(s.domain)}`} onClick={p.close}>
            <SourceFavicon name={s.domain} class="h-4 w-4 block mr-2" /><span class="truncate mr-auto">{s.domain}</span>{i < 9 && <KeybindHint>{i + 1}</KeybindHint>}
          </Link>)}
      </div>
    </div>}
  </div>;
}

function CustomRange({ initial, onClose, onApply, title = 'Custom date range' }: { initial?: [string, string]; onClose: () => void; onApply: (a: string, b: string) => void; title?: string }) {
  const [a, setA] = useState(initial?.[0] || ''); const [b, setB] = useState(initial?.[1] || '');
  const ok = a && b && a <= b;
  return <Dialog title={title} onClose={onClose} footer={<><button class="btn" onClick={onClose}>Cancel</button><button class="btn btn-primary" disabled={!ok} onClick={() => onApply(a, b)}>Apply</button></>}>
    <div class="dialog-body"><div class="form-grid">
      <label class="field">From<input class="input" type="date" value={a} max={b || undefined} onInput={(e) => setA((e.target as HTMLInputElement).value)} /></label>
      <label class="field">To<input class="input" type="date" value={b} min={a || undefined} onInput={(e) => setB((e.target as HTMLInputElement).value)} /></label>
    </div></div>
  </Dialog>;
}

/* ---------- Filters ---------- */
function FilterMenu({ ctx }: { ctx: DashCtx }) {
  const [open, setOpen] = useState(false);
  const [dim, setDim] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const ref = useOutsideClose(open, () => setOpen(false));
  return <div ref={ref} style={{ position: 'relative' }}>
    <button class={cx(popover.toggle.rounded, popover.toggle.ghost, 'justify-center gap-1 px-3')} aria-expanded={open} aria-haspopup="menu" onClick={() => setOpen(!open)}>
      <MagnifyingGlassIcon className="block h-4 w-4" /><span class={popover.toggle.truncatedText}>Filter</span></button>
    {open && <div class="pop" role="menu" style={{ top: 42, right: 0, width: 320, maxHeight: 420, overflowY: 'auto' }}>
      {!ctx.shared && (ctx.segments.length > 0 || ctx.filters.some((f) => f.key !== 'segment')) && <>
        <div class="muted" style={{ padding: '8px 10px 6px', fontSize: 12, fontWeight: 500 }}>Segments</div>
        {ctx.segments.map((sg) => <div key={sg.id} class="menu-item" style={{ paddingRight: 4 }}>
          <button role="menuitem" class="link-btn" style={{ flex: 1, textAlign: 'left', color: 'var(--ink)', fontWeight: 500, padding: '8px 0' }} onClick={() => { ctx.addFilter({ key: 'segment', op: '==', value: String(sg.id) }); setOpen(false); }}>{sg.name}</button>
          <span class="muted" style={{ fontSize: 12 }}>{sg.type === 'site' ? 'Site' : 'Personal'}</span>
          {(sg.type === 'personal' || ctx.canEdit) && <button class="btn btn-ghost btn-icon btn-sm" aria-label={`Delete segment ${sg.name}`} onClick={() => segmentsApi.remove(ctx.domain, sg.id).then(ctx.refreshSegments).catch((e) => toast((e as Error).message))}><Icon name="x" size={13} /></button>}
        </div>)}
        {ctx.filters.some((f) => f.key !== 'segment') && <button role="menuitem" class="menu-item" onClick={() => { setSaving(true); setOpen(false); }}><span style={{ fontWeight: 500, color: 'var(--accent-ink)' }}>Save current filters as a segment…</span></button>}
        <div style={{ height: 1, background: 'var(--line)', margin: '4px 6px' }} />
      </>}
      <div class="muted" style={{ padding: '8px 10px 6px', fontSize: 12, fontWeight: 500 }}>Filter by</div>
      {DIMENSIONS.map((d) => <button key={d.key} role="menuitem" class="menu-item" onClick={() => { setDim(d.key); setOpen(false); }}><span style={{ fontWeight: 500 }}>{d.label}</span><span class="muted" style={{ fontSize: 12 }}>{d.hint}</span></button>)}
      <button role="menuitem" class="menu-item" onClick={() => { setDim('event:props:'); setOpen(false); }}><span style={{ fontWeight: 500 }}>Property</span><span class="muted" style={{ fontSize: 12 }}>Custom props</span></button>
    </div>}
    {dim != null && <FilterDialog ctx={ctx} dimension={dim} onClose={() => setDim(null)} />}
    {saving && <SaveSegment ctx={ctx} onClose={() => setSaving(false)} />}
  </div>;
}

function FilterDialog({ ctx, dimension, onClose }: { ctx: DashCtx; dimension: string; onClose: () => void }) {
  const [op, setOp] = useState<'==' | '!='>('==');
  const [value, setValue] = useState('');
  const [propKey, setPropKey] = useState('');
  const key = dimension === 'event:props:' ? 'event:props:' + propKey : dimension;
  const sq = { period: ctx.q.period, date: ctx.q.date, auth: ctx.q.auth, with_imported: ctx.q.with_imported ? 'true' : undefined };
  const props = useResource(() => dimension !== 'event:props:' ? Promise.resolve([] as string[]) :
    sitesApi.propKeysSeen(ctx.domain, sq).catch(() => [] as string[]).then((k) => k.length ? k : sitesApi.props(ctx.domain).catch(() => [] as string[])), [dimension]);
  const [term, setTerm] = useState('');
  useEffect(() => { const t = setTimeout(() => setTerm(value), 200); return () => clearTimeout(t); }, [value]);
  const name = key.startsWith('event:props:') ? 'custom-prop-values/' + key.slice('event:props:'.length) : key.split(':').pop()!;
  const sugg = useResource(async (): Promise<{ value: string; label: string }[]> => {
    if (key.endsWith(':')) return [];
    try { return await sitesApi.suggest(ctx.domain, name, { ...sq, q: term }); }
    catch { // older servers: fall back to a breakdown and filter locally
      const rows = await stats.breakdown({ ...ctx.q, filters: undefined }, key, ['visitors'], 50).catch(() => []);
      const f = key.startsWith('event:props:') ? name.split('/').pop()! : propName(key);
      return rows.map((r) => String(r[f] ?? '')).filter((v) => v && v.toLowerCase().includes(term.toLowerCase())).map((v) => ({ value: v, label: dimension === 'visit:country' ? countryName(v) : v }));
    }
  }, [key, term]);
  const options = (sugg.data || []).filter((o) => o.value !== '').slice(0, 8);
  const apply = (v: string, label?: string) => { if (!v || key.endsWith(':')) return; ctx.addFilter({ key, op, value: v }, label); onClose(); };
  return <Dialog title={`Filter by ${dimension === 'event:props:' ? 'property' : dimLabel(dimension)}`} onClose={onClose}
    footer={<><button class="btn" onClick={onClose}>Cancel</button><button class="btn btn-primary" disabled={!value || key.endsWith(':')} onClick={() => apply(value)}>Apply filter</button></>}>
    <div class="dialog-body">
      {dimension === 'event:props:' && <label class="field">Property<select class="select" value={propKey} onChange={(e) => setPropKey((e.target as HTMLSelectElement).value)}>
        <option value="">Choose a property</option>{(props.data || []).map((p) => <option key={p}>{p}</option>)}</select></label>}
      <div style={{ display: 'flex', gap: 8 }}>
        <select class="select" aria-label="Operator" style={{ width: 120 }} value={op} onChange={(e) => setOp((e.target as HTMLSelectElement).value as '==')}><option value="==">is</option><option value="!=">is not</option></select>
        <input class="input" autoFocus placeholder={dimension === 'visit:country' ? 'Country code, like DE' : 'Value'} value={value} onInput={(e) => setValue((e.target as HTMLInputElement).value)} onKeyDown={(e) => { if (e.key === 'Enter') apply(value); }} />
      </div>
      {options.length > 0 && <div style={{ display: 'flex', flexDirection: 'column', gap: 2 }}>
        {options.map((o) => <button key={o.value} class="menu-item" onClick={() => apply(o.value, o.label)}><span>{o.label || o.value}</span><span class="muted" style={{ fontSize: 12 }}>{dimension === 'visit:country' ? o.value : ''}</span></button>)}
      </div>}
    </div>
  </Dialog>;
}

/* ---------- Report panels ---------- */
export const propName = (property: string) => property.split(':').pop()!.replace(/^device$/, 'device');
const UTM = [['visit:utm_medium', 'Medium', 'UTM mediums'], ['visit:utm_source', 'Source', 'UTM sources'], ['visit:utm_campaign', 'Campaign', 'UTM campaigns'], ['visit:utm_content', 'Content', 'UTM contents'], ['visit:utm_term', 'Term', 'UTM terms']];

export function rowName(property: string, r: Record<string, unknown>) {
  const p = propName(property);
  if (property === 'visit:city' || property === 'visit:region') return String(r[p + '_name'] ?? r.name ?? r[p] ?? '');
  if (property === 'visit:country') return countryName(String(r[p] ?? ''));
  return String(r[p] ?? '');
}

type Tab = [string, string, string, string];
const fixedFilter = (ctx: DashCtx, key: string) => ctx.filters.find((f) => f.key === key && f.op === '==' && !f.value.includes('|'));
/** CE: a single source filter turns the Sources tab into its referrers, or Google search terms. */
const resolveSources = (tab: string, ctx: DashCtx): [string, string] | null => {
  if (tab !== 'visit:source') return null;
  const f = fixedFilter(ctx, 'visit:source');
  return !f ? null : f.value === 'Google' ? ['gsc', 'Search term'] : ['visit:referrer', 'Referrer'];
};
/** CE: filtering on one browser or OS shows its versions. */
const resolveDevices = (tab: string, ctx: DashCtx): [string, string] | null =>
  tab === 'visit:browser' && fixedFilter(ctx, 'visit:browser') ? ['visit:browser_version', 'Browser version']
    : tab === 'visit:os' && fixedFilter(ctx, 'visit:os') ? ['visit:os_version', 'OS version'] : null;

/** One CE report box: title, text tabs, a 9-row list with icons and coloured bars, and DETAILS. */
function Panel({ ctx, title, tabs, store, resolve, tab: ctlTab, onTab, onPick, before, color, half = true }: {
  ctx: DashCtx; title?: string; tabs: Tab[]; store?: string; resolve?: (tab: string, ctx: DashCtx) => [string, string] | null; color: string; half?: boolean;
  tab?: string; onTab?: (t: string) => void; onPick?: (property: string, value: string, label: string) => void; before?: (tab: string, rows: Record<string, string | number | null>[], loading: boolean, openDetail: () => void) => ComponentChildren | null;
}) {
  // Each report remembers its last tab per site, like CE (sourceTab__, pageTab__, deviceTab__, geoTab__).
  const [own, setOwn] = useState(() => { const t = store ? getPref(store, ctx.domain) : null; return t && tabs.some((x) => x[0] === t) ? t : tabs[0][0]; });
  const tab = ctlTab ?? own;
  const setTab = (t: string) => { if (store) setPref(store, ctx.domain, t); if (onTab) onTab(t); else setOwn(t); };
  const [utm, setUtmState] = useState(() => getPref('utmTab', ctx.domain) || 'visit:utm_campaign');
  const setUtm = (u: string) => { setUtmState(u); setPref('utmTab', ctx.domain, u); };
  const [detail, setDetail] = useState(false);
  const over = resolve?.(tab, ctx);
  const property = over ? over[0] : tab === 'utm' ? utm : tab;
  const cur = tabs.find((t) => t[0] === tab) || tabs[0];
  const utmDef = UTM.find((u) => u[0] === utm)!;
  const col = over ? over[1] : tab === 'utm' ? utmDef[1] : cur[2];
  const heading = title || (tab === 'utm' ? utmDef[2] : over && tab !== 'map' ? (over[0] === 'gsc' ? 'Search terms' : over[0] === 'visit:referrer' ? 'Top referrers' : over[1] + 's') : cur[3]);
  const isGsc = property === 'gsc';
  const data = useResource(() => isGsc
    ? stats.searchTerms(ctx.domain, ctx.q, 9).then((rs) => rs.map((t) => ({ gsc: t.name, visitors: t.visitors, impressions: t.impressions, ctr: t.ctr, position: t.position })))
    : stats.breakdown(ctx.q, property, ['visitors'], tab === 'map' ? 250 : 9), [JSON.stringify(ctx.q), property, tab === 'map']);
  const gscErr = isGsc && data.error ? gscMessage((data.error as { code?: string }).code, ctx.canEdit) : null;
  const rows = data.data || [];
  const loading = data.loading && !data.data;
  const custom = before?.(tab, rows, loading, () => setDetail(true));
  const pct = (r: Record<string, unknown>) => ctx.total ? fmtPctCE((Number(r.visitors) || 0) / ctx.total * 100) : '';
  const goalFilter = ctx.filters.some((f) => f.key === 'event:goal');
  const cols: ListCol[] = [{ key: 'visitors', label: goalFilter ? 'Conversions' : 'Visitors', render: (r) => shortNum(Number(r.visitors) || 0) }];
  if (!goalFilter) cols.push({ key: 'percentage', label: '%', render: pct, showOnHover: true });
  return <div class={half ? reportCard : 'relative w-full mt-5 p-4 flex flex-col bg-white dark:bg-gray-900 shadow-sm rounded-md'}>
    <div class="overflow-x-hidden h-full flex flex-col">
      <div class="w-full flex justify-between gap-x-2">
        <div class="flex gap-x-1 min-w-0"><ReportTitle>{heading}</ReportTitle></div>
        <TabWrapper>
          {tabs.map((t) => t[0] === 'utm'
            ? <DropdownTabButton key="utm" active={tab === 'utm'} options={UTM.map((u) => ({ label: u[2], selected: tab === 'utm' && utm === u[0], onClick: () => { setUtm(u[0]); setTab('utm'); } }))}>{tab === 'utm' ? utmDef[2] : 'Campaigns'}</DropdownTabButton>
            : <TabButton key={t[0]} active={tab === t[0]} onClick={() => setTab(t[0])}>{t[1]}</TabButton>)}
        </TabWrapper>
      </div>
      {custom ? custom : <>
        {gscErr ? <NoData>{gscErr.text}{gscErr.link && <> <Link class="text-indigo-600 dark:text-indigo-400" href={`/${encodeURIComponent(ctx.domain)}/settings/integrations`}>{gscErr.link}</Link></>}</NoData>
          : data.error ? <NoData><ErrorNote error={data.error} /></NoData>
          : loading ? <Loading /> : rows.length === 0 ? <NoData /> : <>
            <ListReport keyLabel={col} rows={rows} cols={cols} color={color}
              name={(r) => rowName(property, r) || '(none)'} icon={(r) => rowIcon(property, r)}
              externalUrl={(r) => pageUrl(ctx.domain, property, r)}
              onPick={isGsc ? undefined : (r) => { const raw = String(r[propName(property)] ?? ''); const label = rowName(property, r); ctx.addFilter({ key: property, op: '==', value: raw }, label); onPick?.(property, raw, label); }} />
            {!isGsc && <MoreLink onClick={() => setDetail(true)} />}
          </>}
      </>}
    </div>
    {detail && <DetailDialog ctx={ctx} property={property} title={heading} col={col} onClose={() => setDetail(false)} />}
  </div>;
}

/** The icon CE puts beside each row: favicons for sources, flags for places, logos for browsers and OSes. */
export function rowIcon(property: string, r: Record<string, unknown>): ComponentChildren {
  const v = String(r[propName(property)] ?? '');
  switch (property) {
    case 'visit:source': case 'visit:referrer': return <SourceFavicon name={v} />;
    case 'visit:country': return <Flag code={v} />;
    case 'visit:region': return <Flag code={v.split('-')[0]} />;
    case 'visit:city': return <Flag code={String(r.country_code ?? r.country ?? '')} />;
    case 'visit:browser': return <BrowserIcon name={v} />;
    case 'visit:browser_version': return <BrowserIcon name={String(r.browser ?? '')} />;
    case 'visit:os': return <OsIcon name={v} />;
    case 'visit:os_version': return <OsIcon name={String(r.os ?? '')} />;
    case 'visit:device': return <ScreenIcon name={v} />;
    default: return null;
  }
}
/** CE links page rows to the live page on hover. */
function pageUrl(domain: string, property: string, r: Record<string, unknown>): string | null {
  if (!['event:page', 'visit:entry_page', 'visit:exit_page'].includes(property)) return null;
  const p = String(r[propName(property)] ?? ''); return p.startsWith('/') ? `https://${domain}${p}` : null;
}

const DETAIL_COLS: Record<string, [Metric, string, (v: number) => string][]> = {
  page: [['visitors', 'Visitors', fmtNum], ['pageviews', 'Pageviews', fmtNum], ['bounce_rate', 'Bounce rate', (v) => fmtPct(v)], ['time_on_page', 'Time on page', fmtDuration], ['scroll_depth', 'Scroll depth', (v) => fmtPct(v)]],
  entry: [['visitors', 'Visitors', fmtNum], ['visits', 'Entrances', fmtNum], ['bounce_rate', 'Bounce rate', (v) => fmtPct(v)], ['visit_duration', 'Visit duration', fmtDuration]],
  exit: [['visitors', 'Unique exits', fmtNum], ['visits', 'Total exits', fmtNum], ['exit_rate', 'Exit rate', (v) => fmtPct(v)]],
  visit: [['visitors', 'Visitors', fmtNum], ['visits', 'Visits', fmtNum], ['bounce_rate', 'Bounce rate', (v) => fmtPct(v)], ['visit_duration', 'Visit duration', fmtDuration]],
};

function DetailDialog({ ctx, property, title, col, onClose }: { ctx: DashCtx; property: string; title: string; col: string; onClose: () => void }) {
  const cols = property === 'event:page' ? DETAIL_COLS.page : property === 'visit:entry_page' ? DETAIL_COLS.entry : property === 'visit:exit_page' ? DETAIL_COLS.exit : DETAIL_COLS.visit;
  const [page, setPage] = useState(1);
  const [rows, setRows] = useState<Record<string, string | number | null>[]>([]);
  const [q, setQ] = useState('');
  // CE remembers each report's sort (order_<report>_by__<domain>).
  const sortKey = `order_${col.toLowerCase().replace(/\s+/g, '_')}_by`;
  const [sort, setSortState] = useState<[Metric, number]>(() => { try { const v = JSON.parse(getPref(sortKey, ctx.domain) || ''); return cols.some((c) => c[0] === v[0]) ? v : ['visitors', -1]; } catch { return ['visitors', -1]; } });
  const setSort = (v: [Metric, number]) => { setSortState(v); setPref(sortKey, ctx.domain, JSON.stringify(v)); };
  const data = useResource(() => stats.breakdown(ctx.q, property, cols.map((c) => c[0]), 100, page)
    .catch(() => stats.breakdown(ctx.q, property, ['visitors'], 100, page)), [page]);
  useEffect(() => { if (data.data) setRows((r) => (page === 1 ? data.data! : r.concat(data.data!))); }, [data.data]);
  const shown = useMemo(() => rows.filter((r) => rowName(property, r).toLowerCase().includes(q.toLowerCase()))
    .sort((a, b) => ((Number(a[sort[0]]) || 0) - (Number(b[sort[0]]) || 0)) * sort[1]), [rows, q, sort]);
  const max = Math.max(1, ...shown.map((r) => Number(r.visitors) || 0));
  const csv = () => {
    const head = [col, ...cols.map((c) => c[1])].join(',');
    const body = shown.map((r) => [JSON.stringify(rowName(property, r)), ...cols.map((c) => r[c[0]] ?? '')].join(',')).join('\n');
    const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([head + '\n' + body], { type: 'text/csv' }));
    a.download = `${ctx.domain}-${propName(property)}.csv`; a.click(); URL.revokeObjectURL(a.href);
  };
  return <Dialog wide title={title} onClose={onClose} head={<>
    <label class="btn" style={{ minWidth: 240, justifyContent: 'flex-start', color: 'var(--muted)', cursor: 'text' }}><Icon name="search" size={15} /><input aria-label="Search rows" placeholder={`Search ${col.toLowerCase()}`} value={q} onInput={(e) => setQ((e.target as HTMLInputElement).value)} style={{ flex: 1, border: 0, outline: 0, background: 'transparent', color: 'var(--ink)' }} /></label>
    <button class="btn" onClick={csv}><Icon name="download" size={15} />CSV</button></>}>
    <div style={{ overflowX: 'auto', maxHeight: '62vh', overflowY: 'auto' }}>
      <div style={{ minWidth: 760, padding: '8px 12px 14px' }}>
        <div class="col-head" style={{ position: 'sticky', top: 0, background: 'var(--card)', zIndex: 1, height: 40, alignItems: 'center', margin: 0 }}>
          <span style={{ flex: 1 }}>{col}</span>
          {cols.map((c) => <button key={c[0]} aria-sort={sort[0] === c[0] ? (sort[1] < 0 ? 'descending' : 'ascending') : 'none'} onClick={() => setSort(sort[0] === c[0] ? [c[0], -sort[1]] : [c[0], -1])}
            style={{ width: 120, border: 0, background: 'transparent', textAlign: 'right', font: 'inherit', letterSpacing: 'inherit', textTransform: 'inherit', padding: 0, color: sort[0] === c[0] ? 'var(--ink)' : 'var(--muted)' }}>{c[1]} {sort[0] === c[0] ? (sort[1] < 0 ? '↓' : '↑') : ''}</button>)}
        </div>
        {data.loading && !rows.length ? <Skeleton rows={8} /> : shown.length === 0 ? <div class="empty">{q ? 'No rows match that search.' : 'No data yet'}</div> :
          shown.map((r, i) => <button key={i} class="bar-row" style={{ height: 40 }} onClick={() => { ctx.addFilter({ key: property, op: '==', value: String(r[propName(property)] ?? '') }, rowName(property, r)); onClose(); }}>
            <span class="fill" style={{ width: ((Number(r.visitors) || 0) / max) * 40 + '%' }} />
            <span class="name">{rowName(property, r) || '(none)'}</span>
            {cols.map((c) => <span key={c[0]} class="num" style={{ width: 120, textAlign: 'right', color: 'var(--ink2)' }}>{r[c[0]] == null ? '—' : c[2](Number(r[c[0]]))}</span>)}
          </button>)}
        {data.data && data.data.length === 100 && <div style={{ display: 'flex', justifyContent: 'center', paddingTop: 10 }}><button class="btn" onClick={() => setPage(page + 1)}>Load more</button></div>}
      </div>
    </div>
  </Dialog>;
}

function Unlock({ domain, slug, onDone }: { domain: string; slug: string; onDone: () => void }) {
  const [pw, setPw] = useState(''); const [err, setErr] = useState<string | null>(null);
  return <div class="page" style={{ minHeight: '90vh', alignItems: 'center', justifyContent: 'center' }}>
    <form class="card card-pad" style={{ width: '100%', maxWidth: 400 }} onSubmit={(e) => { e.preventDefault(); share.unlock(slug, pw).then(onDone).catch((x) => setErr(x.message)); }}>
      <Logo />
      <div><h1 class="display" style={{ fontSize: 22, fontWeight: 600, marginBottom: 4 }}>{domain}</h1><p class="muted" style={{ margin: 0 }}>This dashboard is password protected.</p></div>
      <label class="field">Password<input class="input" type="password" autoFocus required value={pw} onInput={(e) => setPw((e.target as HTMLInputElement).value)} />{err && <span class="error">{err}</span>}</label>
      <button class="btn btn-primary btn-lg">View dashboard</button>
    </form>
  </div>;
}

/** CE's QueryPeriodMenu: the date button and a menu of periods with their keyboard shortcuts. */
function PeriodMenu({ range, date, today, title, cmp, onPick, onCustom }: { range: Period; date?: string; today: string; title: string; cmp: CompareCtl; onPick: (p: Period, d?: string) => void; onCustom: () => void }) {
  const p = usePopover();
  const pick = (fn: () => void) => () => { p.close(); fn(); };
  return <div ref={p.ref} class="min-w-36 md:relative lg:w-48">
    <button class={datemenuButton} aria-expanded={p.open} aria-haspopup="menu" onClick={p.toggle}>
      <span class={popover.toggle.truncatedText}>{title}</span><DateMenuChevron />
    </button>
    {p.open && <div class={cx(popover.transition.fullwidth, 'mt-2 md:w-56 md:left-auto md:origin-top-right')}>
      <div class={popover.panel} role="menu" data-testid="datemenu">
        {PERIOD_GROUPS.map((g, gi) => <Fragment key={gi}>
          {g.map((it) => { const on = isActive(it, range, date, today);
            return <button key={it.id} role="menuitemradio" aria-checked={on} data-selected={on} class={cx(popover.item, 'w-full text-left')} onClick={pick(() => onPick(it.period, it.date?.(today)))}>
              {it.label}<KeybindHint>{it.key}</KeybindHint></button>; })}
          {gi === PERIOD_GROUPS.length - 1 && <button role="menuitemradio" aria-checked={range === 'custom'} data-selected={range === 'custom'} class={cx(popover.item, 'w-full text-left')} onClick={pick(onCustom)}>Custom Range<KeybindHint>C</KeybindHint></button>}
          <MenuSeparator />
        </Fragment>)}
        {cmp.can && <button role="menuitem" class={cx(popover.item, 'w-full text-left')} onClick={pick(() => cmp.set(cmp.enabled ? 'off' : 'previous_period'))}>
          {cmp.enabled ? 'Disable comparison' : 'Compare'}<KeybindHint>X</KeybindHint></button>}
      </div>
    </div>}
  </div>;
}

function qsOf(p: Record<string, string | undefined>) { const u = new URLSearchParams(); Object.entries(p).forEach(([k, v]) => { if (v) u.set(k, v); }); const t = u.toString(); return t ? '?' + t : ''; }

/** CE stores segments with v2 filters: [operator, dimension, clauses]. */
function toV2(f: Filter): unknown[] { return [f.op === '==' ? 'is' : 'is_not', f.key, f.value.split('|')]; }

function SaveSegment({ ctx, onClose }: { ctx: DashCtx; onClose: () => void }) {
  const [name, setName] = useState('');
  const [type, setType] = useState<'personal' | 'site'>('personal');
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const fs = ctx.filters.filter((f) => f.key !== 'segment');
  const save = async () => {
    setBusy(true); setErr(null);
    try {
      const sg = await segmentsApi.create(ctx.domain, { name: name.trim(), type, segment_data: { filters: fs.map(toV2), labels: {} } });
      ctx.refreshSegments(); toast(`Segment "${sg.name}" saved`); onClose();
    } catch (e) { setErr((e as Error).message); } finally { setBusy(false); }
  };
  return <Dialog title="Save as segment" onClose={onClose}
    footer={<><button class="btn" onClick={onClose}>Cancel</button><button class="btn btn-primary" disabled={!name.trim() || busy} onClick={save}>{busy ? 'Saving…' : 'Save segment'}</button></>}>
    <div class="dialog-body">
      <p class="muted" style={{ margin: 0 }}>{fs.map((f) => `${dimLabel(f.key)} ${f.op === '==' ? 'is' : 'is not'} ${f.value}`).join(' and ')}</p>
      <Field label="Name" error={err}><input class="input" autoFocus value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} onKeyDown={(e) => { if (e.key === 'Enter' && name.trim()) save(); }} placeholder="Paying customers" /></Field>
      <Field label="Who can use it" hint={ctx.canEdit ? 'Site segments are shared with everyone who can see this site.' : 'Only editors and owners can save site segments.'}>
        <select class="select" value={type} onChange={(e) => setType((e.target as HTMLSelectElement).value as 'site')}><option value="personal">Only me</option>{ctx.canEdit && <option value="site">Everyone on this site</option>}</select>
      </Field>
    </div>
  </Dialog>;
}

function gscMessage(code: string | undefined, canEdit: boolean): { text: string; link?: string } {
  if (code === 'not_configured') return canEdit ? { text: 'Search terms come from Google Search Console.', link: 'Connect it in site settings' } : { text: 'Search terms aren’t set up for this site.' };
  if (code === 'period_too_recent') return { text: 'Google sends search terms about 36 hours late. Pick a longer period.' };
  if (code === 'unsupported_filters') return { text: 'Search terms can’t be combined with the other filters you have on.' };
  return { text: 'Couldn’t load search terms from Google right now.' };
}

interface CompareCtl { enabled: boolean; mode: CompareMode; matchDow: boolean; label: string; can: boolean; set: (m: CompareMode | 'off') => void; toggleDow: () => void }

/** CE's ComparisonPeriodMenu. */
function CompareMenu({ c }: { c: CompareCtl }) {
  const p = usePopover();
  const pick = (fn: () => void) => () => { p.close(); fn(); };
  const opt = (m: CompareMode | 'off', label: string) => {
    const on = m === 'off' ? !c.enabled : c.enabled && c.mode === m;
    return <button key={m} role="menuitemradio" aria-checked={on} data-selected={on} class={cx(popover.item, 'w-full text-left')} onClick={pick(() => c.set(m))}>{label}</button>;
  };
  return <div ref={p.ref} class="min-w-36 md:relative lg:w-48">
    <button class={datemenuButton} aria-expanded={p.open} aria-haspopup="menu" onClick={p.toggle}>
      <span class={popover.toggle.truncatedText}>{c.label}</span><DateMenuChevron />
    </button>
    {p.open && <div class={cx(popover.transition.fullwidth, 'mt-2 md:w-56 md:left-auto md:origin-top-right')}>
      <div class={popover.panel} role="menu">
        {opt('off', 'Disable comparison')}
        <MenuSeparator />
        {opt('previous_period', 'Previous period')}{opt('year_over_year', 'Year over year')}{opt('custom', 'Custom period')}
        {c.mode !== 'custom' && <><MenuSeparator />
          <button role="menuitemradio" aria-checked={c.matchDow} data-selected={c.matchDow} class={cx(popover.item, 'w-full text-left')} onClick={pick(() => { if (!c.matchDow) c.toggleDow(); })}>Match day of the week</button>
          <button role="menuitemradio" aria-checked={!c.matchDow} data-selected={!c.matchDow} class={cx(popover.item, 'w-full text-left')} onClick={pick(() => { if (c.matchDow) c.toggleDow(); })}>Match exact date</button></>}
      </div>
    </div>}
  </div>;
}

/** Locations, as CE: a world map tab (the default), and drilling down country → regions → cities as you filter. */
function Locations({ ctx }: { ctx: DashCtx }) {
  const tabs: Tab[] = [['map', 'Map', 'Country', 'Locations'], ['visit:country', 'Countries', 'Country', 'Countries'], ['visit:region', 'Regions', 'Region', 'Regions'], ['visit:city', 'Cities', 'City', 'Cities']];
  const [tab, setTabState] = useState(() => { const t = getPref('geoTab', ctx.domain); return t && tabs.some((x) => x[0] === t) ? t : 'map'; });
  const setTab = (t: string) => { setTabState(t); setPref('geoTab', ctx.domain, t); };
  const [prefersList, setPrefersList] = useState(false);
  const hasCountry = ctx.filters.some((f) => f.key.startsWith('visit:country')), hasRegion = ctx.filters.some((f) => f.key.startsWith('visit:region'));
  const prev = useRef({ hasCountry, hasRegion });
  useEffect(() => {
    // Zoom back out when the filter that zoomed in is removed.
    if (tab === 'visit:region' && prev.current.hasCountry && !hasCountry) setTab(prefersList ? 'visit:country' : 'map');
    if (tab === 'visit:city' && prev.current.hasRegion && !hasRegion) setTab('visit:region');
    prev.current = { hasCountry, hasRegion };
  }, [hasCountry, hasRegion]);
  const pick = (property: string) => {
    if (property === 'visit:country') { setPrefersList(tab === 'visit:country'); setTab('visit:region'); }
    else if (property === 'visit:region') setTab('visit:city');
  };
  return <Panel ctx={ctx} tabs={tabs} tab={tab} onTab={setTab} color={BAR.locations}
    resolve={(t) => t === 'map' ? ['visit:country', 'Country'] : null} onPick={pick}
    before={(t, rows, loading, openDetail) => t !== 'map' ? null : loading ? <Loading /> :
      <div class="flex flex-col relative grow">
        <div class="mt-4" />
        <div class="relative mx-auto w-full" style={{ maxWidth: 475 }}>
          <WorldMap values={new Map(rows.map((r) => [String(r.country ?? ''), Number(r.visitors) || 0]))}
            onPick={(code) => { ctx.addFilter({ key: 'visit:country', op: '==', value: code }); setPrefersList(false); setTab('visit:region'); }} />
        </div>
        <div class="mt-auto"><MoreLink onClick={openDetail} /></div>
      </div>} />;
}
