import { useEffect, useState } from 'preact/hooks';
import { getPref, setPref } from '../lib/prefs';
import { sites as sitesApi, stats } from '../lib/api';
import { useResource } from '../lib/hooks';
import { Link } from '../lib/router';
import { ErrorNote } from '../components/ui';
import { BAR, DropdownTabButton, ListReport, Loading, NoData, ReportTitle, TabButton, TabWrapper, fmtPctCE, shortNum, type ListCol } from '../components/ce';
import type { DashCtx } from './Dashboard';

type Tab = 'goals' | 'props' | 'funnels';

export function Conversions({ ctx }: { ctx: DashCtx }) {
  // Remembered per site like CE: behavioursTab__, prop_key__ (per goal when a goal filter is on), behavioursTabFunnel__.
  const [tab, setTabState] = useState<Tab>(() => { const t = getPref('behavioursTab', ctx.domain); return t === 'props' || t === 'funnels' ? t : 'goals'; });
  const setTab = (t: Tab) => { setTabState(t); setPref('behavioursTab', ctx.domain, t); };
  const goalF = ctx.filters.find((f) => f.key === 'event:goal' && f.op === '==')?.value;
  const propStore = goalF ? `${goalF}__prop_key` : 'prop_key';
  const [prop, setPropState] = useState(() => getPref(propStore, ctx.domain) || '');
  useEffect(() => { setPropState(getPref(propStore, ctx.domain) || getPref('prop_key', ctx.domain) || ''); }, [propStore]);
  const setProp = (k: string) => { setPropState(k); setPref(propStore, ctx.domain, k); };
  const [funnelId, setFunnelIdState] = useState<number | null>(null);
  const qk = JSON.stringify(ctx.q);
  const goals = useResource(() => tab === 'goals' ? stats.breakdown(ctx.q, 'event:goal', ['visitors', 'events', 'conversion_rate'], 20) : Promise.resolve(undefined), [qk, tab]);
  const propKeys = useResource(() => ctx.shared ? Promise.resolve([] as string[]) : sitesApi.props(ctx.domain).catch(() => [] as string[])
    // Like CE: with no allowlist, list the keys that appear in the data.
    .then((keys) => keys.length ? keys : sitesApi.propKeysSeen(ctx.domain, { period: ctx.q.period, date: ctx.q.date, auth: ctx.q.auth }).catch(() => [] as string[])), [ctx.domain, qk]);
  const key = (prop && (!propKeys.data || propKeys.data.includes(prop)) ? prop : '') || propKeys.data?.[0] || '';
  const props = useResource(() => tab === 'props' && key ? stats.breakdown(ctx.q, 'event:props:' + key, ['visitors', 'events', 'conversion_rate'], 20) : Promise.resolve(undefined), [qk, tab, key]);
  const funnels = useResource(() => ctx.shared ? Promise.resolve([]) : sitesApi.funnels(ctx.domain).catch(() => []), [ctx.domain]);
  const storedFunnel = getPref('behavioursTabFunnel', ctx.domain);
  const fid = funnelId ?? funnels.data?.find((f) => f.name === storedFunnel)?.id ?? funnels.data?.[0]?.id ?? null;
  const setFunnelId = (id: number | null) => { setFunnelIdState(id); const f = funnels.data?.find((x) => x.id === id); if (f) setPref('behavioursTabFunnel', ctx.domain, f.name); };
  const funnel = useResource(() => tab === 'funnels' && fid != null ? sitesApi.funnelResult(ctx.domain, fid, { period: ctx.q.period, ...(ctx.q.date ? { date: ctx.q.date } : {}), ...(ctx.q.filters ? { filters: ctx.q.filters } : {}) }) : Promise.resolve(undefined), [qk, tab, fid]);

  const listRes = tab === 'goals' ? goals : props;
  const rows = listRes.data || [];
  const nameKey = tab === 'goals' ? 'goal' : key;
  const settings = `/${encodeURIComponent(ctx.domain)}/settings/`;
  const hasRevenue = rows.some((r) => r.total_revenue != null);
  const cols: ListCol[] = [
    { key: 'visitors', label: tab === 'goals' ? 'Uniques' : 'Visitors', render: (r) => shortNum(Number(r.visitors) || 0) },
    { key: 'events', label: tab === 'goals' ? 'Total' : 'Events', render: (r) => shortNum(Number(r.events) || 0), hiddenOnMobile: true },
    ...(hasRevenue ? [{ key: 'total_revenue', label: 'Revenue', render: (r: Record<string, unknown>) => r.total_revenue == null ? '-' : String(r.total_revenue), hiddenOnMobile: true }] : []),
    { key: 'conversion_rate', label: 'CR', render: (r) => fmtPctCE(Number(r.conversion_rate)) },
  ];
  const title = tab === 'goals' ? 'Goal conversions' : tab === 'props' ? 'Custom properties' : (funnels.data?.find((f) => f.id === fid)?.name || 'Funnels');

  return <div class="items-start justify-between block w-full mt-6 md:flex relative">
    <div class="w-full p-4 bg-white rounded-md shadow-sm dark:bg-gray-900">
      <div class="flex justify-between w-full">
        <div class="flex gap-x-1"><ReportTitle>{title + (ctx.range === 'realtime' ? ' (last 30min)' : '')}</ReportTitle></div>
        <TabWrapper>
          <TabButton active={tab === 'goals'} onClick={() => setTab('goals')}>Goals</TabButton>
          <TabButton active={tab === 'props'} onClick={() => setTab('props')}>Properties</TabButton>
          {(funnels.data?.length ?? 0) > 0
            ? <DropdownTabButton active={tab === 'funnels'} options={funnels.data!.map((f) => ({ label: f.name, selected: tab === 'funnels' && fid === f.id, onClick: () => { setFunnelId(f.id); setTab('funnels'); } }))}>Funnels</DropdownTabButton>
            : <TabButton active={tab === 'funnels'} onClick={() => setTab('funnels')}>Funnels</TabButton>}
        </TabWrapper>
      </div>

      {tab === 'props' && (propKeys.data?.length ?? 0) > 0 && <div class="w-full mt-4" style={{ minHeight: 40 }}>
        <select aria-label="Property" value={key} onChange={(e) => setProp((e.target as HTMLSelectElement).value)}
          class="pl-2 pr-8 py-1 bg-transparent dark:text-gray-300 rounded-md shadow-sm border border-gray-300 dark:bg-gray-750 dark:border-gray-750 text-sm w-full">
          {propKeys.data!.map((k) => <option key={k}>{k}</option>)}</select>
      </div>}

      {tab !== 'funnels' && (
        tab === 'props' && propKeys.data && propKeys.data.length === 0 ? <Empty text="No custom properties found." link={ctx.shared ? undefined : settings + 'properties'} linkText="Add a property" />
          : listRes.error ? <NoData><ErrorNote error={listRes.error} /></NoData>
          : listRes.loading && !listRes.data ? <Loading />
          : rows.length === 0 ? <Empty text={tab === 'goals' ? 'No data yet' : 'No data yet'} link={tab === 'goals' && !ctx.shared ? settings + 'goals' : undefined} linkText="Set up goals" />
          : <ListReport keyLabel={tab === 'goals' ? 'Goal' : key} rows={rows} cols={cols} color={BAR.behaviours} colMinWidth={90}
              name={(r) => String(r[nameKey] ?? '(none)')}
              onPick={(r) => ctx.addFilter({ key: tab === 'goals' ? 'event:goal' : 'event:props:' + key, op: '==', value: String(r[nameKey] ?? '') })} />)}

      {tab === 'funnels' && <>
        {funnels.data && funnels.data.length === 0 ? <Empty text="No funnels yet. A funnel shows where visitors drop off between goals." link={ctx.shared ? undefined : settings + 'funnels'} linkText="Create a funnel" />
          : funnel.error ? <NoData><ErrorNote error={funnel.error} /></NoData>
          : !funnel.data ? <Loading />
          : <Funnel steps={funnel.data.steps} />}
      </>}
    </div>
  </div>;
}

/** CE's funnel: one bar per step, the visitors who got there, and the dropoff from the step before. */
function Funnel({ steps }: { steps: { name: string; visitors: number; conversion_rate: number; dropoff: number; dropoff_percentage: number }[] }) {
  const first = steps[0]?.visitors || 1;
  return <div class="mt-6 grid gap-4" style={{ gridTemplateColumns: `repeat(${Math.max(1, steps.length)}, minmax(0, 1fr))` }}>
    {steps.map((s, i) => <div key={i} class="flex flex-col gap-2 min-w-0">
      <div class="text-xs font-semibold text-gray-500 dark:text-gray-400 uppercase tracking-wide truncate" title={s.name}>{s.name}</div>
      <div class="h-60 flex items-end rounded-sm bg-gray-100 dark:bg-gray-800 overflow-hidden"><div class="w-full rounded-t-sm" style={{ height: Math.max(1, (s.visitors / first) * 100) + '%', background: 'rgb(101,116,205)' }} /></div>
      <div class="flex justify-between items-baseline"><span class="font-bold text-lg dark:text-gray-100">{shortNum(s.visitors)}</span><span class="text-sm font-medium text-gray-700 dark:text-gray-300">{fmtPctCE(s.conversion_rate)}</span></div>
      <div class="text-xs text-gray-500 dark:text-gray-400">{i === 0 ? 'Entered the funnel' : `Dropoff ${fmtPctCE(s.dropoff_percentage)} (${shortNum(s.dropoff)})`}</div>
    </div>)}
  </div>;
}

function Empty({ text, link, linkText }: { text: string; link?: string; linkText: string }) {
  return <NoData>{text}{link && <div class="mt-2 text-sm"><Link class="text-indigo-600 dark:text-indigo-400 hover:underline" href={link}>{linkText}</Link></div>}</NoData>;
}
