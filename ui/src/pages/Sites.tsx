import { useEffect, useRef, useState } from 'preact/hooks';
import { MagnifyingGlassIcon, PlusIcon } from '@heroicons/react/20/solid';
import { Cog6ToothIcon, EllipsisVerticalIcon } from '@heroicons/react/24/outline';
import { ChangeArrow, cx, popover, usePopover } from '../components/ce';
import { sites as api, type SiteSummary } from '../lib/api';
import { fmtNum } from '../lib/format';
import { useResource } from '../lib/hooks';
import { Link, navigate } from '../lib/router';
import { Dialog, ErrorNote, Field, Icon, TopBar, Footer, toast } from '../components/ui';
import { snippet, TIMEZONES } from './settings/shared';

export function Sites({ initials, adding }: { initials?: string; adding?: boolean }) {
  const list = useResource(api.list, []);
  const inv = useResource(() => api.invitations().catch(() => []), []);
  const [q, setQ] = useState('');
  const searchRef = useRef<HTMLInputElement>(null);
  // CE: "/" focuses the search box.
  useEffect(() => { const k = (e: KeyboardEvent) => { if (e.key === '/' && !(e.target as HTMLElement).closest('input,textarea,select')) { e.preventDefault(); searchRef.current?.focus(); } }; document.addEventListener('keydown', k); return () => document.removeEventListener('keydown', k); }, []);
  useEffect(() => { document.title = 'My sites · Oxide Analytics'; }, []);
  const shown = (list.data || []).filter((s) => s.domain.includes(q.trim().toLowerCase()))
    .sort((a, b) => Number(!!b.pinned) - Number(!!a.pinned) || a.domain.localeCompare(b.domain));

  return <div class="flex flex-col min-h-screen bg-gray-50 dark:bg-gray-950">
    <TopBar initials={initials} />
    <main class="flex-1"><div class="container pt-6">
      <div class="group mt-6 pb-5 border-b border-gray-200 dark:border-gray-750 flex items-center gap-2">
        <h2 class="text-xl font-bold leading-7 text-gray-900 dark:text-gray-100 sm:text-2xl md:text-3xl sm:leading-9 min-w-0 truncate">My sites</h2>
      </div>

      {(inv.data || []).map((i) => <div key={i.invitation_id} class="mt-4 rounded-md bg-indigo-100/60 dark:bg-indigo-900/40 p-4 flex flex-wrap items-center gap-3">
        <div class="flex-1 min-w-[220px] text-sm text-gray-900 dark:text-gray-100"><b>{i.type === 'transfer' ? `${i.inviter || 'Someone'} wants to transfer ${i.site} to you` : `You were invited to ${i.type === 'team' ? (i.team?.name || 'a team') : i.site}`}</b>{i.type !== 'transfer' && <span class="text-gray-600 dark:text-gray-400"> as {i.role}{i.inviter ? `, by ${i.inviter}` : ''}</span>}</div>
        <button class="btn btn-sm" onClick={() => api.rejectInvitation(i.invitation_id).then(inv.refresh)}>Decline</button>
        <button class="btn btn-sm btn-primary" onClick={() => api.acceptInvitation(i.invitation_id).then(() => { inv.refresh(); list.refresh(); toast('Invitation accepted'); }).catch((x) => toast(x.message))}>Accept</button>
      </div>)}

      {list.data && list.data.length > 0 && <div class="relative z-10 pt-4 flex flex-col sm:flex-row sm:items-center sm:justify-between gap-y-2">
        <form class="flex items-center" onSubmit={(e) => e.preventDefault()}>
          <div class="text-gray-800 text-sm inline-flex items-center">
            <div class="relative rounded-md flex">
              <div class="pointer-events-none absolute inset-y-0 left-0 flex items-center pl-3"><MagnifyingGlassIcon className="feather size-4 text-gray-400" /></div>
              <input type="text" aria-label="Search sites" placeholder="Press / to search sites" value={q} onInput={(e) => setQ((e.target as HTMLInputElement).value)} ref={searchRef}
                class="w-full sm:w-80 pl-9 pr-3 h-10 text-sm text-gray-900 dark:text-white rounded-md border border-gray-300 dark:border-gray-750 bg-white dark:bg-gray-750 focus:outline-none focus:ring-3 focus:ring-indigo-500/20 focus:border-indigo-500" />
            </div>
          </div>
        </form>
        <Link href="/sites/new" class="whitespace-nowrap truncate inline-flex items-center justify-center gap-x-2 max-w-fit font-medium rounded-md px-3.5 py-2.5 text-sm transition-all duration-150 cursor-pointer bg-indigo-600 text-white hover:bg-indigo-700 hover:no-underline"><PlusIcon className="size-4" /> Add website</Link>
      </div>}

      <ErrorNote error={list.error} />
      {list.loading && !list.data ? <ul class="my-6 grid grid-cols-1 gap-6 sm:grid-cols-2 lg:grid-cols-3 list-none p-0">{[0, 1, 2].map((i) => <li key={i} class="bg-white dark:bg-gray-900 rounded-md shadow-sm p-6"><div class="flex flex-col gap-y-2 h-[160px] animate-pulse"><div class="flex-[2] dark:bg-gray-750 bg-gray-100 rounded-md" /><div class="flex-1 dark:bg-gray-750 bg-gray-100 rounded-md" /></div></li>)}</ul> :
        list.data && list.data.length === 0 ? <div class="flex flex-col items-center justify-center py-8 sm:py-12 max-w-md mx-auto">
          <h3 class="text-center text-base font-medium text-gray-900 dark:text-gray-100 leading-7">Add your first website</h3>
          <p class="text-center text-sm mt-1 text-gray-500 dark:text-gray-400 leading-5 text-pretty">Add the domain, paste one script tag, and visits start showing up.</p>
          <div class="flex flex-col sm:flex-row gap-3 mt-6"><Link class="btn btn-primary hover:no-underline" href="/sites/new"><PlusIcon className="size-4" /> Add website</Link></div>
        </div> :
        shown.length === 0 ? <p class="mt-4 dark:text-gray-100 text-center">No sites found. Try a different search term.</p> :
        <ul class="my-6 grid grid-cols-1 gap-6 sm:grid-cols-2 lg:grid-cols-3 list-none p-0">{shown.map((s) => <SiteCard key={s.domain} s={s} onPin={list.refresh} />)}</ul>}
    </div></main>
    <Footer />
    {adding && <AddSite onClose={() => navigate('/sites')} onCreated={list.refresh} />}
  </div>;
}

/** CE's site card (live/sites.ex): favicon and domain, the 24h visitors chart, the count and the change. */
function SiteCard({ s, onPin }: { s: SiteSummary; onPin: () => void }) {
  const p = usePopover();
  const series = s.series || [];
  const max = Math.max(1, ...series); const H = 80, tick = 20;
  const pts = series.map((v, i) => `${i * tick},${Math.round(H - v * (H / max))}`);
  const id = 'g' + s.domain.replace(/[^a-z0-9]/gi, '');
  const ch = s.change;
  return <li class="group relative">
    <Link href={`/${encodeURIComponent(s.domain)}`} class="block hover:no-underline">
      <div class="col-span-1 flex flex-col gap-y-5 bg-white dark:bg-gray-900 rounded-md shadow-sm p-6 group-hover:shadow-lg cursor-pointer transition duration-100">
        <div class="w-full flex items-center justify-between gap-x-2.5">
          <img src={`/favicon/sources/${encodeURIComponent(s.domain)}`} alt="" class="size-[18px] shrink-0" />
          <div class="flex-1 w-full"><h3 class="text-gray-900 font-medium text-md sm:text-lg leading-[22px] truncate dark:text-gray-100 m-0" style={{ width: 'calc(100% - 4rem)' }}>{s.domain}</h3></div>
        </div>
        <span class="flex flex-col gap-y-5 text-gray-600 dark:text-gray-400 text-sm truncate">
          <span class="max-w-sm sm:max-w-none text-indigo-500">
            {pts.length > 1 ? <svg viewBox={`0 -1 ${(pts.length - 1) * tick} ${H + 3}`} class="w-full">
              <defs><linearGradient id={id} x1="0" x2="0" y1="0" y2="1"><stop offset="0%" stop-color="rgba(97,95,255,0.16)" /><stop offset="100%" stop-color="rgba(97,95,255,0)" /></linearGradient>
                <clipPath id={id + 'c'}><polyline points={[`0,${H + 1}`, ...pts, `${(pts.length - 1) * tick},${H + 1}`, `0,${H + 1}`].join(' ')} /></clipPath></defs>
              <rect x="0" y="1" width={pts.length * tick} height={H} fill={`url(#${id})`} clip-path={`url(#${id}c)`} />
              <polyline fill="none" stroke="currentColor" stroke-width="2.6" points={pts.join(' ')} />
            </svg> : <div style={{ height: 80 }} />}
          </span>
          <div class="flex justify-between items-end">
            <div class="flex flex-col">
              <p class="text-lg sm:text-xl font-bold text-gray-900 dark:text-gray-100 m-0">{fmtNum(s.visitors_24h ?? 0)}</p>
              <p class="text-gray-600 dark:text-gray-400 m-0">visitor{s.visitors_24h === 1 ? '' : 's'} in last 24h</p>
            </div>
            {ch != null && <p class="text-sm text-gray-900 dark:text-gray-100 m-0"><ChangeArrow change={ch} /></p>}
          </div>
        </span>
      </div>
    </Link>
    <div class="absolute right-1 top-3.5" ref={p.ref}>
      <button class="relative size-10 rounded-md text-gray-400 hover:text-gray-900 dark:hover:text-gray-100" aria-label={`Options for ${s.domain}`} aria-haspopup="menu" aria-expanded={p.open} onClick={p.toggle}>
        <EllipsisVerticalIcon className="absolute top-3 right-3 size-5 transition-colors duration-150" />
      </button>
      {p.open && <div class="absolute right-4 z-20 min-w-40 flex flex-col gap-0.5 p-1 rounded-md shadow-lg bg-white dark:bg-gray-800 ring-1 ring-black/5" role="menu">
        {s.role !== 'viewer' && <Link class={cx(popover.item, 'gap-x-2 !justify-start hover:no-underline text-gray-800 dark:text-gray-200')} href={`/${encodeURIComponent(s.domain)}/settings/general`}><Cog6ToothIcon className="size-5 text-gray-600 dark:text-gray-400" />Settings</Link>}
        <button class={cx(popover.item, 'gap-x-2 !justify-start w-full text-left')} onClick={() => { p.close(); api.pin(s.domain, !s.pinned).then(onPin); }}>
          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill={s.pinned ? 'currentColor' : 'none'} stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.5" class={s.pinned ? 'size-[1.15rem] text-indigo-600' : 'size-5 text-gray-600 dark:text-gray-400'}><path d="m4 20 4.5-4.5-.196.196M14.314 21.005l-5.657-5.657L3 9.69l1.228-1.228a3 3 0 0 1 3.579-.501l.58.322 7.34-5.664 5.658 5.657-5.665 7.34.323.581a3 3 0 0 1-.501 3.578l-1.228 1.229Z" /></svg>
          {s.pinned ? 'Unpin site' : 'Pin site'}</button>
      </div>}
    </div>
  </li>;
}

function AddSite({ onClose, onCreated }: { onClose: () => void; onCreated: () => void }) {
  const [step, setStep] = useState(1);
  const [domain, setDomain] = useState('');
  const [tz, setTz] = useState(Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC');
  const [err, setErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [created, setCreated] = useState<{ script_url?: string } | null>(null);
  const clean = domain.trim().toLowerCase().replace(/^https?:\/\//, '').replace(/^www\./, '').replace(/\/.*$/, '');
  const create = async () => {
    setBusy(true); setErr(null);
    try { const s = await api.create({ domain: clean, timezone: tz }); let url: string | undefined = (s?.installation?.script_url as string | undefined) || undefined; if (!url) { try { url = ((await api.get(clean)).installation?.script_url as string | undefined) || undefined; } catch { /* fall back to the domain snippet */ } } setCreated({ script_url: url }); onCreated(); setStep(2); }
    catch (e) { setErr((e as Error).message); } finally { setBusy(false); }
  };
  return <Dialog title={step === 1 ? 'Add a website' : step === 2 ? 'Install the script' : 'Waiting for the first pageview'} onClose={onClose}
    footer={<>
      <button class="btn" onClick={() => (step === 1 ? onClose() : setStep(step - 1))}>{step === 1 ? 'Cancel' : 'Back'}</button>
      {step === 1 && <button class="btn btn-primary" disabled={!clean || busy} onClick={create}>{busy ? 'Adding…' : 'Continue'}</button>}
      {step === 2 && <button class="btn btn-primary" onClick={() => setStep(3)}>I added it</button>}
      {step === 3 && <Link class="btn btn-primary" href={`/${encodeURIComponent(clean)}`} style={{ textDecoration: 'none' }}>Go to dashboard</Link>}
    </>}>
    <div class="dialog-body">
      <div class="muted" style={{ fontSize: 12.5, fontWeight: 500, display: 'flex', gap: 8 }}>{['Site', 'Install', 'Verify'].map((l, i) => <span key={l} style={{ color: step === i + 1 ? 'var(--ink)' : undefined }}>{i + 1} {l}{i < 2 ? '  —' : ''}</span>)}</div>
      {step === 1 && <>
        <Field label="Domain" hint="No https:// or www. Subdomains are fine." error={err}><input class="input" autoFocus placeholder="example.com" value={domain} onInput={(e) => setDomain((e.target as HTMLInputElement).value)} onKeyDown={(e) => { if (e.key === 'Enter' && clean) create(); }} /></Field>
        <Field label="Reporting time zone"><select class="select" value={tz} onChange={(e) => setTz((e.target as HTMLSelectElement).value)}>{TIMEZONES().map((z) => <option key={z}>{z}</option>)}</select></Field>
      </>}
      {step === 2 && <>
        <p class="muted" style={{ margin: 0 }}>Paste this in the &lt;head&gt; of every page on {clean}. Extras like outbound links can be turned on later in site settings.</p>
        <div class="code">{snippet(clean, created || {})}</div>
        <div><button class="btn btn-sm" onClick={() => navigator.clipboard?.writeText(snippet(clean, created || {})).then(() => toast('Snippet copied'))}><Icon name="copy" size={14} />Copy snippet</button></div>
      </>}
      {step === 3 && <>
        <p class="muted" style={{ margin: 0 }}>Open {clean} in another tab. Your dashboard fills in as soon as a visit arrives.</p>
        <span style={{ display: 'flex', alignItems: 'center', gap: 8, fontWeight: 500, color: 'var(--ink2)' }}><span class="live-dot" />Listening for events…</span>
      </>}
    </div>
  </Dialog>;
}
