import { useEffect, useRef, useState } from 'preact/hooks';
import { sites as api, shieldValue, type EmailReports, type ExportStatus, type Goal, type ShieldKind, type SiteImport } from '../../lib/api';
import { fmtBytes, fmtDate, fmtNum, timeAgo } from '../../lib/format';
import { useInterval, useResource } from '../../lib/hooks';
import { Card, ConfirmButton, Dialog, ErrorNote, Field, Icon, Skeleton, Switch, toast } from '../../components/ui';

const goalName = (g: Goal) => g.display_name || g.event_name || (g.page_path ? `Visit ${g.page_path}` : 'Goal');

export function GoalsSection({ domain }: { domain: string }) {
  const goals = useResource(() => api.goals(domain), [domain]);
  const [adding, setAdding] = useState(false);
  const [kind, setKind] = useState<'event' | 'page' | 'revenue'>('event');
  const [value, setValue] = useState(''); const [currency, setCurrency] = useState('USD'); const [err, setErr] = useState<string | null>(null);
  const submit = (e: Event) => { e.preventDefault(); setErr(null);
    const b = kind === 'page' ? { page_path: value } : { event_name: value, currency: kind === 'revenue' ? currency : null };
    api.addGoal(domain, b).then(() => { setAdding(false); setValue(''); goals.refresh(); }).catch((x) => setErr(x.message)); };
  return <Card title="Goals" desc="Pageviews and custom events you count as conversions." action={<button class="btn btn-primary" onClick={() => setAdding(true)}>Add goal</button>}>
    <ErrorNote error={goals.error} />
    {!goals.data ? (goals.error ? null : <Skeleton rows={3} h={48} />) : goals.data.length === 0 ? <div class="empty">No goals yet. Add a pageview or a custom event to start counting conversions.</div> :
      <div>{goals.data.map((g) => <div key={g.id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{goalName(g)}</div><div class="sub">{g.page_path ? 'Pageview' : g.currency ? `Custom event · revenue in ${g.currency}` : 'Custom event'}</div></div>
        <span class="badge">{g.page_path ? 'Pageview' : g.currency ? 'Revenue' : 'Event'}</span>
        <ConfirmButton label="Delete" title={`Delete “${goalName(g)}”?`} body="Its conversions stop showing on the dashboard. Funnels using it are removed too." confirmLabel="Delete goal" onConfirm={() => api.deleteGoal(domain, g.id).then(goals.refresh)} /></div>)}</div>}
    {adding && <Dialog title="Add goal" onClose={() => setAdding(false)}><form onSubmit={submit}>
      <div class="dialog-body">
        <div class="seg" role="group" aria-label="Goal type" style={{ alignSelf: 'flex-start' }}>{([['event', 'Custom event'], ['page', 'Pageview'], ['revenue', 'Revenue']] as const).map(([k, l]) => <button type="button" key={k} aria-pressed={kind === k} onClick={() => setKind(k)}>{l}</button>)}</div>
        <Field label={kind === 'page' ? 'Page path' : 'Event name'} hint={kind === 'page' ? 'Use * as a wildcard, like /blog/*' : 'The name you send with plausible("…")'} error={err}>
          <input class="input" required autoFocus placeholder={kind === 'page' ? '/pricing' : 'Signup'} value={value} onInput={(e) => setValue((e.target as HTMLInputElement).value)} /></Field>
        {kind === 'revenue' && <Field label="Currency"><select class="select" value={currency} onChange={(e) => setCurrency((e.target as HTMLSelectElement).value)}>{['USD', 'EUR', 'GBP', 'INR', 'JPY', 'CAD', 'AUD', 'CHF', 'SEK', 'BRL'].map((c) => <option key={c}>{c}</option>)}</select></Field>}
      </div>
      <div class="dialog-foot"><button type="button" class="btn" onClick={() => setAdding(false)}>Cancel</button><button class="btn btn-primary">Add goal</button></div></form></Dialog>}
  </Card>;
}

export function FunnelsSection({ domain }: { domain: string }) {
  const funnels = useResource(() => api.funnels(domain), [domain]);
  const goals = useResource(() => api.goals(domain), [domain]);
  const [adding, setAdding] = useState(false); const [name, setName] = useState(''); const [steps, setSteps] = useState<number[]>([0, 0]);
  const valid = name.trim() && steps.length >= 2 && steps.every((s) => s > 0);
  return <Card title="Funnels" desc="Ordered goals that show where visitors drop off. 2 to 8 steps." action={<button class="btn btn-primary" disabled={(goals.data?.length ?? 0) < 2} onClick={() => setAdding(true)}>New funnel</button>}>
    <ErrorNote error={funnels.error} />
    {goals.data && goals.data.length < 2 && <div class="notice notice-accent">You need at least two goals to make a funnel.</div>}
    {!funnels.data ? (funnels.error ? null : <Skeleton rows={2} h={48} />) : funnels.data.length === 0 ? <div class="empty">No funnels yet.</div> :
      <div>{funnels.data.map((f) => <div key={f.id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{f.name}</div><div class="sub">{f.steps.map((s) => s.display_name || s.name || s.event_name || (s.page_path ? `Visit ${s.page_path}` : 'Goal')).join(' → ')}</div></div>
        <span class="badge">{f.steps.length} steps</span>
        <ConfirmButton label="Delete" title={`Delete “${f.name}”?`} body="The funnel is removed from the dashboard. Its goals stay." confirmLabel="Delete funnel" onConfirm={() => api.deleteFunnel(domain, f.id).then(funnels.refresh)} /></div>)}</div>}
    {adding && <Dialog title="New funnel" onClose={() => setAdding(false)} footer={<><button class="btn" onClick={() => setAdding(false)}>Cancel</button>
      <button class="btn btn-primary" disabled={!valid} onClick={() => api.addFunnel(domain, { name, steps: steps.map((goal_id) => ({ goal_id })) }).then(() => { setAdding(false); setName(''); setSteps([0, 0]); funnels.refresh(); }).catch((x) => toast(x.message))}>Create funnel</button></>}>
      <div class="dialog-body">
        <Field label="Name"><input class="input" autoFocus value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} placeholder="Signup flow" /></Field>
        {steps.map((s, i) => <div key={i} style={{ display: 'flex', gap: 8, alignItems: 'flex-end' }}>
          <div style={{ flex: 1 }}><Field label={`Step ${i + 1}`}><select class="select" value={String(s)} onChange={(e) => setSteps(steps.map((x, j) => (j === i ? Number((e.target as HTMLSelectElement).value) : x)))}>
            <option value="0">Choose a goal</option>{(goals.data || []).map((g) => <option key={g.id} value={String(g.id)}>{goalName(g)}</option>)}</select></Field></div>
          {steps.length > 2 && <button class="btn btn-ghost btn-icon" aria-label={`Remove step ${i + 1}`} onClick={() => setSteps(steps.filter((_, j) => j !== i))}><Icon name="x" /></button>}
        </div>)}
        {steps.length < 8 && <div><button class="btn btn-sm" onClick={() => setSteps([...steps, 0])}><Icon name="plus" size={14} />Add step</button></div>}
      </div></Dialog>}
  </Card>;
}

export function PropsSection({ domain }: { domain: string }) {
  const props = useResource(() => api.props(domain), [domain]);
  const [key, setKey] = useState('');
  return <Card title="Custom properties" desc="Property keys that show up on the dashboard and in filters.">
    <form onSubmit={(e) => { e.preventDefault(); api.addProp(domain, key.trim()).then(() => { setKey(''); props.refresh(); }).catch((x) => toast(x.message)); }} style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
      <input class="input" aria-label="Property key" placeholder="author" value={key} onInput={(e) => setKey((e.target as HTMLInputElement).value)} style={{ flex: '1 1 240px', width: 'auto' }} />
      <button class="btn btn-primary" disabled={!key.trim()}>Add property</button></form>
    <ErrorNote error={props.error} />
    {!props.data ? (props.error ? null : <Skeleton rows={2} h={48} />) : props.data.length === 0 ? <div class="empty">No properties yet.</div> :
      <div>{props.data.map((p) => <div key={p} class="list-row"><div class="main" style={{ fontFamily: 'var(--mono)', fontSize: 13 }}>{p}</div>
        <ConfirmButton label="Remove" title={`Remove “${p}”?`} body="It stops showing on the dashboard. Data already collected is kept." confirmLabel="Remove" onConfirm={() => api.deleteProp(domain, p).then(props.refresh)} /></div>)}</div>}
  </Card>;
}

export function IntegrationsSection({ domain }: { domain: string }) {
  const gsc = useResource(() => api.gsc(domain), [domain]);
  // The Google callback lands here with ?gsc=connected|denied|unavailable|error.
  const [gscFlash] = useState(() => {
    const v = new URLSearchParams(location.search).get('gsc');
    if (!v) return null;
    history.replaceState(null, '', location.pathname);
    return v === 'connected' ? { ok: true, text: 'Search Console connected. Pick the property for this site below.' }
      : v === 'denied' ? { ok: false, text: 'Google access wasn’t granted, so nothing was connected.' }
      : v === 'unavailable' ? { ok: false, text: 'Google isn’t set up on this server.' }
      : { ok: false, text: 'Connecting to Google failed. Try again.' };
  });
  const tokens = useResource(() => api.pluginTokens(domain), [domain]);
  const [fresh, setFresh] = useState<string | null>(null);
  return <>
    <Card title="Google Search Console" desc="Shows the search terms that brought visitors from Google, in the Sources report when you filter by Google."
      action={gsc.data?.connected
        ? <ConfirmButton label="Disconnect" title="Disconnect Search Console?" body="Search terms stop showing on the dashboard. You can connect again any time." confirmLabel="Disconnect" onConfirm={() => api.gscUnlink(domain).then(gsc.refresh)} />
        : <button class="btn" disabled={!gsc.data?.configured} onClick={() => api.gscAuthorize(domain).then((r) => location.assign(r.redirect_url)).catch((x) => toast(x.message))}>Continue with Google</button>}>
      <ErrorNote error={gsc.error} />
      {gscFlash && <div class={'notice ' + (gscFlash.ok ? 'notice-accent' : 'notice-error')} role="status">{gscFlash.text}</div>}
      {gsc.data && !gsc.data.configured && <div class="notice notice-accent">Google isn’t set up on this server yet. Set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET, then restart.</div>}
      {gsc.data?.error === 'google_auth_error' && <div class="notice notice-error">Google rejected the saved sign-in. Disconnect and connect again.</div>}
      {gsc.data?.error === 'failed_to_list_sites' && <div class="notice notice-error">Couldn’t load your Search Console properties from Google. Try again in a minute.</div>}
      {gsc.data?.connected && <>
        {gsc.data.email && <div class="muted" style={{ fontSize: 13 }}>Signed in as {gsc.data.email}</div>}
        {gsc.data.properties && gsc.data.properties.length > 0
          ? <Field label="Property" hint="The Search Console property that matches this site.">
              <select class="select" value={gsc.data.property || ''} onChange={(e) => api.gscSetProperty(domain, (e.target as HTMLSelectElement).value).then((d) => { gsc.setData(d); toast('Property saved'); }).catch((x) => toast(x.message))}>
                {!gsc.data.property && <option value="">Choose a property</option>}
                {gsc.data.properties.map((p) => <option key={p} value={p}>{p.replace(/^sc-domain:/, 'Domain: ')}</option>)}
              </select></Field>
          : gsc.data.properties && <div class="notice">This Google account has no Search Console properties. Add {domain} in Search Console first.</div>}
      </>}
    </Card>
    <Card title="Plugins API tokens" desc="Tokens for the WordPress plugin and other integrations." action={<button class="btn btn-primary" onClick={() => api.addPluginToken(domain, 'WordPress').then((r) => { setFresh(r.token); tokens.refresh(); }).catch((x) => toast(x.message))}>New token</button>}>
      {fresh && <div class="notice notice-accent"><strong>Copy this token now. It won't be shown again.</strong><code style={{ fontFamily: 'var(--mono)', wordBreak: 'break-all' }}>{fresh}</code></div>}
      <ErrorNote error={tokens.error} />
      {!tokens.data ? (tokens.error ? null : <Skeleton rows={1} h={48} />) : tokens.data.length === 0 ? <div class="empty">No tokens yet.</div> :
        <div>{tokens.data.map((t) => <div key={t.id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{t.description}</div><div class="sub">…{t.hint} · created {timeAgo(t.inserted_at)} · used {timeAgo(t.last_used_at)}</div></div>
          <ConfirmButton label="Revoke" title="Revoke this token?" body="The plugin using it stops working." confirmLabel="Revoke" onConfirm={() => api.deletePluginToken(domain, t.id).then(tokens.refresh)} /></div>)}</div>}
    </Card>
  </>;
}

export function EmailReportsSection({ domain }: { domain: string }) {
  const r = useResource(() => api.emailReports(domain), [domain]);
  const save = (next: EmailReports) => { r.setData(next); api.updateEmailReports(domain, next).then(r.setData).catch((x) => { toast(x.message); r.refresh(); }); };
  if (!r.data) return <><ErrorNote error={r.error} /><Skeleton h={160} /></>;
  const d = r.data;
  return <>
    <Card title="Email reports" desc="A summary of the week or month, sent to these addresses.">
      <Recipients label="Weekly report" sub="Every Monday" v={d.weekly} onChange={(weekly) => save({ ...d, weekly })} />
      <Recipients label="Monthly report" sub="On the 1st of each month" v={d.monthly} onChange={(monthly) => save({ ...d, monthly })} />
    </Card>
    <Card title="Traffic alerts" desc="An email when current visitors jump above, or daily visitors fall below, a threshold.">
      <Alert label="Traffic spike" unit="current visitors, at least" v={d.spike} onChange={(spike) => save({ ...d, spike })} />
      <Alert label="Traffic drop" unit="visitors in 12 hours, fewer than" v={d.drop} onChange={(drop) => save({ ...d, drop })} />
    </Card>
  </>;
}
function Recipients({ label, sub, v, onChange: set }: { label: string; sub: string; v: { recipients: string[] } | null; onChange: (v: { recipients: string[] } | null) => void }) {
  const [email, setEmail] = useState('');
  const list = v?.recipients ?? [];
  const onChange = (l: string[]) => set({ recipients: l });
  return <div style={{ borderTop: '1px solid var(--line2)', paddingTop: 14, display: 'flex', flexDirection: 'column', gap: 10 }}>
    <div class="row-flex"><div style={{ flex: 1 }}><div style={{ fontWeight: 600 }}>{label}</div><div class="muted">{sub}</div></div><Switch label={label} checked={!!v} onChange={(on) => set(on ? { recipients: list } : null)} /></div>
    {v && <div class="row-flex">{list.map((e) => <span class="chip" key={e}>{e}<button aria-label={`Remove ${e}`} onClick={() => onChange(list.filter((x) => x !== e))}><Icon name="x" size={12} stroke={2.4} /></button></span>)}
      <form onSubmit={(ev) => { ev.preventDefault(); if (email && !list.includes(email)) onChange([...list, email]); setEmail(''); }} style={{ display: 'flex', gap: 6 }}>
        <input class="input" type="email" aria-label={`Add recipient to ${label}`} placeholder="Add email" value={email} onInput={(e) => setEmail((e.target as HTMLInputElement).value)} style={{ height: 32, width: 200 }} /><button class="btn btn-sm">Add</button></form></div>}
  </div>;
}
function Alert({ label, unit, v, onChange }: { label: string; unit: string; v: EmailReports['spike']; onChange: (v: EmailReports['spike']) => void }) {
  const [t, setT] = useState(String(v?.threshold ?? 10)); const [email, setEmail] = useState('');
  return <div style={{ borderTop: '1px solid var(--line2)', paddingTop: 14, display: 'flex', flexDirection: 'column', gap: 10 }}>
    <div class="row-flex" style={{ gap: 12 }}>
      <div style={{ flex: 1, minWidth: 220 }}><div style={{ fontWeight: 600 }}>{label}</div><div class="muted">{v ? `Sends to ${v.recipients.length || 'no'} recipient${v.recipients.length === 1 ? '' : 's'}` : 'Off'}</div></div>
      {v && <label class="row-flex muted" style={{ gap: 6 }}>{unit}<input class="input num" type="number" min={1} value={t} onInput={(e) => setT((e.target as HTMLInputElement).value)} onBlur={() => onChange({ ...v, threshold: Number(t) || 1 })} style={{ width: 90, height: 32 }} /></label>}
      <Switch label={label} checked={!!v} onChange={(on) => onChange(on ? { threshold: Number(t) || 10, recipients: v?.recipients || [] } : null)} />
    </div>
    {v && <div class="row-flex">{v.recipients.map((e) => <span class="chip" key={e}>{e}<button aria-label={`Remove ${e}`} onClick={() => onChange({ ...v, recipients: v.recipients.filter((x) => x !== e) })}><Icon name="x" size={12} stroke={2.4} /></button></span>)}
      <form onSubmit={(ev) => { ev.preventDefault(); if (email && !v.recipients.includes(email)) onChange({ ...v, recipients: [...v.recipients, email] }); setEmail(''); }} style={{ display: 'flex', gap: 6 }}>
        <input class="input" type="email" aria-label={`Add recipient to ${label}`} placeholder="Add email" value={email} onInput={(e) => setEmail((e.target as HTMLInputElement).value)} style={{ height: 32, width: 200 }} /><button class="btn btn-sm">Add</button></form></div>}
  </div>;
}

const SHIELDS: [ShieldKind, string, string, string][] = [
  ['ip', 'IP addresses', '203.0.113.42', 'Visits from these IPs are dropped. Your own address is a good first entry.'],
  ['country', 'Countries', 'RU', 'Two-letter country codes to drop.'],
  ['page', 'Pages', '/admin/**', 'Pageviews on these paths are dropped. ** matches any depth.'],
  ['hostname', 'Hostnames', 'app.example.com', 'When set, only these hostnames are counted.'],
];
export function ShieldsSection({ domain }: { domain: string }) {
  const [kind, setKind] = useState<ShieldKind>('ip');
  const def = SHIELDS.find((s) => s[0] === kind)!;
  const rules = useResource(() => api.shields(domain, kind), [domain, kind]);
  const [value, setValue] = useState(''); const [desc, setDesc] = useState('');
  return <Card title="Shields" desc="Leave out traffic you never want counted. Blocked visits are dropped, not stored.">
    <div class="tabs" role="tablist" aria-label="Shield type" style={{ alignSelf: 'flex-start' }}>{SHIELDS.map(([k, l]) => <button key={k} role="tab" aria-selected={kind === k} onClick={() => setKind(k)}>{l}</button>)}</div>
    <p class="muted" style={{ margin: 0 }}>{def[3]}</p>
    <form onSubmit={(e) => { e.preventDefault(); api.addShield(domain, kind, { value: value.trim(), description: desc.trim() || undefined }).then(() => { setValue(''); setDesc(''); rules.refresh(); }).catch((x) => toast(x.message)); }} style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
      <input class="input" aria-label="Value" required placeholder={def[2]} value={value} onInput={(e) => setValue((e.target as HTMLInputElement).value)} style={{ flex: '1 1 200px', width: 'auto' }} />
      <input class="input" aria-label="Description" placeholder="Note (optional)" value={desc} onInput={(e) => setDesc((e.target as HTMLInputElement).value)} style={{ flex: '1 1 200px', width: 'auto' }} />
      <button class="btn btn-primary">Add rule</button></form>
    <ErrorNote error={rules.error} />
    {!rules.data ? (rules.error ? null : <Skeleton rows={2} h={48} />) : rules.data.length === 0 ? <div class="empty">No {def[1].toLowerCase()} blocked.</div> :
      <div>{rules.data.map((r) => <div key={r.id} class="list-row"><div class="main"><div style={{ fontWeight: 500, fontFamily: kind === 'country' ? undefined : 'var(--mono)', fontSize: 13 }}>{shieldValue(r)}</div>{r.description && <div class="sub">{r.description}</div>}</div>
        <ConfirmButton label="Remove" title="Remove this rule?" body={<>Traffic matching <strong>{shieldValue(r)}</strong> is counted again from now on.</>} confirmLabel="Remove rule" onConfirm={() => api.deleteShield(domain, kind, r.id).then(rules.refresh)} /></div>)}</div>}
  </Card>;
}

const SRC: Record<SiteImport['source'], string> = { csv: 'CSV import', google_analytics_4: 'Google Analytics 4', universal_analytics: 'Universal Analytics', noop: 'Manual' };
export function ImportsSection({ domain }: { domain: string }) {
  const imports = useResource(() => api.imports(domain), [domain]);
  const exp = useResource(() => api.latestExport(domain).catch(() => ({ status: 'none' } as ExportStatus)), [domain]);
  const running = imports.data?.some((i) => i.status === 'pending' || i.status === 'importing');
  useInterval(() => { imports.refresh(); }, running ? 3000 : null);
  useInterval(() => { exp.refresh(); }, exp.data?.status === 'preparing' ? 3000 : null);
  const fileRef = useRef<HTMLInputElement>(null);
  const [uploading, setUploading] = useState(false); const [err, setErr] = useState<string | null>(null); const [drag, setDrag] = useState(false);
  const upload = (files: FileList | null) => {
    if (!files || !files.length) return; setUploading(true); setErr(null);
    api.importCsv(domain, files).then((r) => { toast(r.clamped ? 'Import started. Dates that overlap your native stats were left out.' : 'Import started'); imports.refresh(); })
      .catch((x) => setErr(importError(x)))
      .finally(() => { setUploading(false); if (fileRef.current) fileRef.current.value = ''; });
  };
  const [picking, setPicking] = useState(() => new URLSearchParams(location.search).get('ga4') === 'pick');
  const importError = (x: { code?: string; message: string }) => x.code === 'no_time_window' ? 'Nothing to import: every date already has native stats.' : x.code === 'invalid_filename' ? 'These files don’t look like a Plausible CSV export. Use the zip or the CSVs from it, with their original names.' : x.code === 'import_in_progress' ? 'Another import is still running. Try again when it finishes.' : x.code === 'ga4_session_expired' ? 'The Google sign-in expired. Choose Continue with Google again.' : x.message;
  const status = (i: SiteImport) => i.status === 'completed' ? <span class="badge badge-good">✓ Completed</span> : i.status === 'failed' ? <span class="badge badge-bad" title={i.error || ''}>! Failed</span> :
    <span style={{ display: 'flex', flexDirection: 'column', gap: 4 }}><span class="badge badge-accent">↻ {i.status === 'pending' ? 'Queued' : `Importing${i.progress != null ? ' ' + Math.round(i.progress * 100) + '%' : '…'}`}</span>
      {i.progress != null && <span style={{ height: 4, borderRadius: 4, background: 'var(--line2)', overflow: 'hidden' }}><span style={{ display: 'block', height: '100%', width: i.progress * 100 + '%', background: 'var(--accent)' }} /></span>}</span>;
  return <>
    <Card title="Import data" desc="Bring in history from before you started tracking. Imported data sits next to native stats and never overwrites them.">
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(260px, 1fr))', gap: 12 }}>
        <div style={{ border: '1px solid var(--line)', borderRadius: 12, padding: 18, display: 'flex', flexDirection: 'column', gap: 10 }}>
          <div class="row-flex" style={{ gap: 10 }}><span class="cc" aria-hidden="true" style={{ width: 32, height: 32, borderRadius: 8 }}><Icon name="chart" /></span><strong style={{ fontWeight: 600 }}>Google Analytics 4</strong></div>
          <p class="muted" style={{ margin: 0, fontSize: 13 }}>Sign in with Google, pick a property and a date range. We fill in everything up to your first native pageview.</p>
          <button class="btn" style={{ marginTop: 'auto', alignSelf: 'flex-start' }} onClick={() => api.ga4Authorize(domain).then((r) => location.assign(r.redirect_url)).catch((x) => toast(x.message))}>Continue with Google</button>
        </div>
        <div onDragOver={(e) => { e.preventDefault(); setDrag(true); }} onDragLeave={() => setDrag(false)} onDrop={(e) => { e.preventDefault(); setDrag(false); upload(e.dataTransfer?.files ?? null); }}
          style={{ border: `1px dashed ${drag ? 'var(--accent)' : 'var(--line)'}`, background: drag ? 'var(--soft)' : 'transparent', borderRadius: 12, padding: 18, display: 'flex', flexDirection: 'column', gap: 10 }}>
          <div class="row-flex" style={{ gap: 10 }}><span class="cc" aria-hidden="true" style={{ width: 32, height: 32, borderRadius: 8 }}><Icon name="upload" /></span><strong style={{ fontWeight: 600 }}>CSV files</strong></div>
          <p class="muted" style={{ margin: 0, fontSize: 13 }}>Drop the zip or the CSV files from a Plausible export here. Every file is checked before anything is written.</p>
          <input ref={fileRef} type="file" multiple accept=".csv,.zip" class="sr-only" id="csv-files" onChange={(e) => upload((e.target as HTMLInputElement).files)} />
          <button class="btn" style={{ marginTop: 'auto', alignSelf: 'flex-start' }} disabled={uploading} onClick={() => fileRef.current?.click()}>{uploading ? 'Uploading…' : 'Choose files'}</button>
        </div>
      </div>
      {err && <div class="notice notice-error" role="alert">{err}</div>}
    </Card>
    {picking && <Ga4Picker domain={domain} onClose={() => { setPicking(false); history.replaceState(null, '', location.pathname); }}
      onStarted={(r) => { toast(r.clamped ? 'Import started. Dates that overlap your native stats were left out.' : 'Import started'); imports.refresh(); }} onError={(x) => setErr(importError(x))} />}
    <Card title="Existing imports" desc="Delete an import to remove only its rows. Use the Imported data switch on the dashboard to show or hide them.">
      <ErrorNote error={imports.error} notFound="This server doesn't list imports yet." />
      {!imports.data ? (imports.error ? null : <Skeleton rows={2} h={52} />) : imports.data.length === 0 ? <div class="empty">No imports yet.</div> :
        <div style={{ overflowX: 'auto' }}><div style={{ minWidth: 640 }}>
          <div class="col-head" style={{ padding: '0 12px 8px' }}><span style={{ flex: 1 }}>Source</span><span style={{ width: 210 }}>Date range</span><span style={{ width: 90, textAlign: 'right' }}>Pageviews</span><span style={{ width: 140 }}>Status</span><span style={{ width: 60 }} /></div>
          {imports.data.map((i) => <div key={i.id} class="list-row" style={{ flexWrap: 'nowrap' }}>
            <div style={{ flex: 1, minWidth: 0 }}><div style={{ fontWeight: 500 }}>{SRC[i.source] || i.source}</div><div class="sub" style={{ overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>{i.status === 'failed' && i.error ? i.error : i.label}</div></div>
            <span class="num" style={{ width: 210, color: 'var(--ink2)' }}>{fmtDate(i.start_date, 'long')} – {fmtDate(i.end_date, 'long')}</span>
            <span class="num" style={{ width: 90, textAlign: 'right', fontWeight: 500 }}>{i.pageviews == null ? '—' : fmtNum(i.pageviews)}</span>
            <span style={{ width: 140 }}>{status(i)}</span>
            <span style={{ width: 60, display: 'flex', justifyContent: 'flex-end' }}><ConfirmButton class="btn btn-ghost btn-icon" ariaLabel="Delete import" label={<Icon name="trash" />} title="Delete this import?"
              body={<>Imported rows from {fmtDate(i.start_date, 'long')} to {fmtDate(i.end_date, 'long')} are removed. Native stats are not touched.</>} confirmLabel="Delete import" onConfirm={() => api.deleteImport(domain, i.id).then(imports.refresh)} /></span>
          </div>)}
        </div></div>}
    </Card>
    <Card title="Export data" desc="Every report as CSV in one zip, the same format the CSV import reads. Big sites take a few minutes, and we email you the link."
      action={exp.data?.status === 'preparing' ? <span class="row-flex" style={{ gap: 10, color: 'var(--ink2)', fontWeight: 500 }}><span class="skeleton" style={{ width: 120, height: 6 }} />Preparing…</span> :
        exp.data?.status === 'ready' ? <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'flex-end', gap: 4 }}>
          <a class="btn btn-accent" href={exp.data.download_url || api.exportDownloadUrl(domain)} style={{ textDecoration: 'none' }}><Icon name="download" />Download zip{exp.data.size_bytes ? `, ${fmtBytes(exp.data.size_bytes)}` : ''}</a>
          <span class="muted" style={{ fontSize: 12.5 }}>{exp.data.filename}{exp.data.expires_at ? ` · link works until ${new Date(exp.data.expires_at).toLocaleString()}` : ''}</span>
          <button class="link-btn" style={{ fontSize: 12.5 }} onClick={() => api.startExport(domain).then(exp.setData).catch((x) => toast(x.message))}>Make a fresh export</button></div> :
        <button class="btn btn-primary" onClick={() => api.startExport(domain).then(exp.setData).catch((x) => toast(x.message))}>Prepare export</button>}>
      {exp.data?.status === 'failed' && <div class="notice notice-error">The last export failed. Try again, and check the server logs if it keeps failing.</div>}
    </Card>
  </>;
}

function Ga4Picker({ domain, onClose, onStarted, onError }: { domain: string; onClose: () => void; onStarted: (r: { clamped: boolean }) => void; onError: (x: { code?: string; message: string }) => void }) {
  const props = useResource(() => api.ga4Properties(domain), [domain]);
  const [pick, setPick] = useState(''); const [busy, setBusy] = useState(false);
  useEffect(() => { if (props.error) { onError(props.error as Error & { code?: string }); onClose(); } }, [props.error]);
  return <Dialog title="Import from Google Analytics 4" onClose={onClose} footer={<><button class="btn" onClick={onClose}>Cancel</button>
    <button class="btn btn-primary" disabled={!pick || busy} onClick={() => { setBusy(true); api.ga4Import(domain, pick).then((r) => { onStarted(r); onClose(); }).catch((x) => { onError(x); onClose(); }); }}>{busy ? 'Starting…' : 'Start import'}</button></>}>
    <div class="dialog-body">
      <p class="muted" style={{ margin: 0 }}>Pick the property that tracked {domain}. We import every day it has data, up to your first native pageview.</p>
      {!props.data ? (props.error ? null : <Skeleton rows={3} h={40} />) : props.data.accounts.length === 0 ? <div class="empty">This Google account has no GA4 properties.</div> :
        <div role="radiogroup" aria-label="GA4 property" style={{ display: 'flex', flexDirection: 'column', gap: 12, maxHeight: 360, overflowY: 'auto' }}>
          {props.data.accounts.map((a) => <div key={a.name}><div class="col-head" style={{ padding: '0 4px 6px' }}>{a.name}</div>
            {a.properties.map((p) => <label key={p.id} class="menu-item" style={{ cursor: 'pointer', justifyContent: 'flex-start' }}>
              <input type="radio" name="ga4" value={p.id} checked={pick === p.id} onChange={() => setPick(p.id)} style={{ accentColor: 'var(--accent)' }} />
              <span style={{ flex: 1, fontWeight: 500 }}>{p.name}</span><span class="muted num" style={{ fontSize: 12 }}>{p.id}</span></label>)}</div>)}
        </div>}
    </div>
  </Dialog>;
}
