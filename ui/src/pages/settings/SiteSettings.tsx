import { useEffect, useState } from 'preact/hooks';
import { sites as api, type Installation, type Role, type Site } from '../../lib/api';
import { timeAgo } from '../../lib/format';
import { useResource } from '../../lib/hooks';
import { navigate } from '../../lib/router';
import { Card, ConfirmButton, Dialog, ErrorNote, Field, Icon, Skeleton, Switch, SettingsLayout, toast } from '../../components/ui';
import { EXTENSIONS, snippet, TIMEZONES } from './shared';
import { EmailReportsSection, FunnelsSection, GoalsSection, ImportsSection, IntegrationsSection, PropsSection, ShieldsSection } from './Sections';

const SECTIONS: [string, string][] = [['general', 'General'], ['people', 'People'], ['visibility', 'Visibility'], ['goals', 'Goals'], ['funnels', 'Funnels'], ['properties', 'Custom properties'], ['integrations', 'Integrations'], ['email-reports', 'Email reports'], ['shields', 'Shields'], ['imports-exports', 'Imports & exports'], ['danger-zone', 'Danger zone']];

export function SiteSettings({ domain, section, initials }: { domain: string; section: string; initials?: string }) {
  const site = useResource(() => api.get(domain), [domain]);
  const sec = SECTIONS.some((s) => s[0] === section) ? section : 'general';
  useEffect(() => { document.title = `Settings · ${domain}`; }, [domain]);
  const base = `/${encodeURIComponent(domain)}/settings/`;
  return <SettingsLayout initials={initials} back={{ href: `/${encodeURIComponent(domain)}`, label: 'Back to stats' }} title={`Settings for ${domain}`}
    sections={SECTIONS} current={sec} href={(k) => base + k}>
          <ErrorNote error={site.error} />
          {!site.data ? (site.error ? null : <Skeleton h={180} rows={2} />) : <>
            {sec === 'general' && <General site={site.data} onSaved={(s) => { site.setData(s); if (s.domain !== domain) navigate(`/${encodeURIComponent(s.domain)}/settings/general`, true); }} />}
            {sec === 'people' && <People domain={domain} />}
            {sec === 'visibility' && <Visibility site={site.data} onSaved={site.setData} />}
            {sec === 'goals' && <GoalsSection domain={domain} />}
            {sec === 'funnels' && <FunnelsSection domain={domain} />}
            {sec === 'properties' && <PropsSection domain={domain} />}
            {sec === 'integrations' && <IntegrationsSection domain={domain} />}
            {sec === 'email-reports' && <EmailReportsSection domain={domain} />}
            {sec === 'shields' && <ShieldsSection domain={domain} />}
            {sec === 'imports-exports' && <ImportsSection domain={domain} />}
            {sec === 'danger-zone' && <DangerZone domain={domain} />}
          </>}
  </SettingsLayout>;
}

function General({ site, onSaved }: { site: Site; onSaved: (s: Site) => void }) {
  const [domain, setDomain] = useState(site.domain); const [tz, setTz] = useState(site.timezone);
  const [ext, setExt] = useState<Installation>(site.installation || {});
  const [err, setErr] = useState<string | null>(null);
  const dirty = domain !== site.domain || tz !== site.timezone;
  const save = (e: Event) => { e.preventDefault(); setErr(null); api.update(site.domain, { domain, timezone: tz }).then((s) => { onSaved(s); toast('Saved'); }).catch((x) => setErr(x.message)); };
  const toggle = (k: string, v: boolean) => { const next = { ...ext, [k]: v }; setExt(next); api.updateTracker(site.domain, { installation_type: ext.installation_type || 'manual', ...next }).catch((x) => { toast(x.message); setExt(ext); }); };
  const code = snippet(site.domain, { ...ext, script_url: site.installation?.script_url });
  return <>
    <Card title="Site details" desc="The domain you track and the time zone your reports use.">
      <form onSubmit={save} style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
        <div class="form-grid">
          <Field label="Domain" hint="Changing it keeps your stats. Update data-domain in your snippet too." error={err}><input class="input" value={domain} onInput={(e) => setDomain((e.target as HTMLInputElement).value)} /></Field>
          <Field label="Reporting time zone"><select class="select" value={tz} onChange={(e) => setTz((e.target as HTMLSelectElement).value)}>{TIMEZONES().map((z) => <option key={z}>{z}</option>)}</select></Field>
        </div>
        <div style={{ display: 'flex', justifyContent: 'flex-end' }}><button class="btn btn-primary" disabled={!dirty}>Save changes</button></div>
      </form>
    </Card>
    <Card title="Site installation" desc="Paste this in the <head> of every page. Turn on the extras you need and the snippet updates.">
      <div class="code">{code}</div>
      <div><button class="btn btn-sm" onClick={() => navigator.clipboard?.writeText(code).then(() => toast('Snippet copied'))}><Icon name="copy" size={14} />Copy snippet</button></div>
      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(260px, 1fr))', gap: '4px 16px' }}>
        {EXTENSIONS.map(([k, l, d]) => <div key={k} style={{ display: 'flex', alignItems: 'center', gap: 12, padding: '8px 0' }}>
          <Switch checked={!!ext[k]} onChange={(v) => toggle(k, v)} label={l} /><div><div style={{ fontWeight: 500 }}>{l}</div><div class="muted" style={{ fontSize: 12.5 }}>{d}</div></div></div>)}
      </div>
    </Card>
  </>;
}

const ROLES: Role[] = ['editor', 'viewer'];
function People({ domain }: { domain: string }) {
  const members = useResource(() => api.members(domain), [domain]);
  const [inviting, setInviting] = useState(false);
  const [email, setEmail] = useState(''); const [role, setRole] = useState<Role>('viewer'); const [err, setErr] = useState<string | null>(null);
  return <Card title="People" desc="Team members see every team site. Guests see only this one." action={<button class="btn btn-primary" onClick={() => setInviting(true)}>Invite member</button>}>
    <ErrorNote error={members.error} />
    {!members.data ? (members.error ? null : <Skeleton rows={3} h={48} />) : <div>
      {members.data.members.map((m) => <div key={m.user_id} class="list-row">
        <div class="main"><div style={{ fontWeight: 500 }}>{m.name || m.email}</div><div class="sub">{m.email}{m.guest ? ' · guest' : ' · team member'}</div></div>
        {m.role === 'owner' || !m.guest ? <span class="badge" style={{ textTransform: 'capitalize' }}>{m.role}</span> : <>
          <select class="select" aria-label={`Role for ${m.email}`} value={m.role} onChange={(e) => api.updateMember(domain, m.user_id, (e.target as HTMLSelectElement).value as Role).then(members.refresh).catch((x) => toast(x.message))} style={{ width: 120, height: 32 }}>{ROLES.map((r) => <option key={r} value={r}>{r[0].toUpperCase() + r.slice(1)}</option>)}</select>
          <ConfirmButton label="Remove" title={`Remove ${m.email}?`} body="They lose access to this site right away." confirmLabel="Remove" onConfirm={() => api.removeMember(domain, m.user_id).then(members.refresh)} />
        </>}
      </div>)}
      {members.data.invitations.map((i) => <div key={i.invitation_id} class="list-row">
        <div class="main"><div style={{ fontWeight: 500 }}>{i.email}</div><div class="sub">Invited {timeAgo(i.inserted_at)} as {i.role}</div></div>
        <span class="badge badge-accent">Pending</span>
        <ConfirmButton label="Cancel" title={`Cancel the invitation to ${i.email}?`} body="The link in their email stops working." confirmLabel="Cancel invitation" onConfirm={() => api.cancelInvitation(domain, i.invitation_id).then(members.refresh)} />
      </div>)}
    </div>}
    {inviting && <Dialog title="Invite member" onClose={() => setInviting(false)}><form onSubmit={(e) => { e.preventDefault(); setErr(null); api.invite(domain, { email, role }).then(() => { setInviting(false); setEmail(''); members.refresh(); toast('Invitation sent'); }).catch((x) => setErr(x.message)); }}>
      <div class="dialog-body"><Field label="Email" error={err}><input class="input" type="email" required autoFocus value={email} onInput={(e) => setEmail((e.target as HTMLInputElement).value)} /></Field>
        <Field label="Role" hint="Editors can change settings, goals and imports. Viewers only see stats. To add admins, invite them to your team in account settings."><select class="select" value={role} onChange={(e) => setRole((e.target as HTMLSelectElement).value as Role)}>{ROLES.map((r) => <option key={r} value={r}>{r[0].toUpperCase() + r.slice(1)}</option>)}</select></Field></div>
      <div class="dialog-foot"><button type="button" class="btn" onClick={() => setInviting(false)}>Cancel</button><button class="btn btn-primary">Send invitation</button></div></form></Dialog>}
  </Card>;
}

function Visibility({ site, onSaved }: { site: Site; onSaved: (s: Site) => void }) {
  const links = useResource(() => api.sharedLinks(site.domain), [site.domain]);
  const [creating, setCreating] = useState(false); const [name, setName] = useState(''); const [pw, setPw] = useState('');
  const publicUrl = `${location.origin}/${site.domain}`;
  return <>
    <Card title="Public dashboard" desc={site.public ? <>Anyone can see stats at <a href={publicUrl}>{publicUrl}</a>.</> : 'Only people you invite can see stats.'}
      action={<Switch checked={site.public} label="Public dashboard" onChange={(v) => api.update(site.domain, { public: v }).then(onSaved).catch((x) => toast(x.message))} />} />
    <Card title="Shared links" desc="Private links you can hand out, with an optional password." action={<button class="btn btn-primary" onClick={() => setCreating(true)}>New link</button>}>
      <ErrorNote error={links.error} />
      {!links.data ? (links.error ? null : <Skeleton rows={2} h={48} />) : links.data.length === 0 ? <div class="empty">No shared links yet.</div> :
        <div>{links.data.map((l) => <div key={l.slug} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{l.name}</div><div class="sub">Created {timeAgo(l.inserted_at)}{l.password_protected ? ' · password protected' : ''}</div></div>
          <button class="btn btn-sm" onClick={() => navigator.clipboard?.writeText(l.url).then(() => toast('Link copied'))}><Icon name="copy" size={14} />Copy link</button>
          <ConfirmButton label="Delete" title="Delete this link?" body="People using it lose access." confirmLabel="Delete link" onConfirm={() => api.deleteSharedLink(site.domain, l.slug).then(links.refresh)} /></div>)}</div>}
    </Card>
    {creating && <Dialog title="New shared link" onClose={() => setCreating(false)}><form onSubmit={(e) => { e.preventDefault(); api.addSharedLink(site.domain, { name, password: pw || undefined }).then(() => { setCreating(false); setName(''); setPw(''); links.refresh(); }).catch((x) => toast(x.message)); }}>
      <div class="dialog-body"><Field label="Name" hint="Only you see this, like Investors."><input class="input" required autoFocus value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} /></Field>
        <Field label="Password (optional)"><input class="input" type="password" value={pw} onInput={(e) => setPw((e.target as HTMLInputElement).value)} /></Field></div>
      <div class="dialog-foot"><button type="button" class="btn" onClick={() => setCreating(false)}>Cancel</button><button class="btn btn-primary">Create link</button></div></form></Dialog>}
  </>;
}

function DangerZone({ domain }: { domain: string }) {
  const [email, setEmail] = useState('');
  return <>
    <Card title="Transfer ownership" desc="Hand the site to another account. You stay on as an admin.">
      <form onSubmit={(e) => { e.preventDefault(); api.transfer(domain, email).then(() => { toast('Transfer request sent'); setEmail(''); }).catch((x) => toast(x.message)); }} style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
        <input class="input" type="email" required placeholder="new-owner@example.com" aria-label="New owner email" value={email} onInput={(e) => setEmail((e.target as HTMLInputElement).value)} style={{ flex: '1 1 260px', width: 'auto' }} />
        <button class="btn">Send transfer request</button></form>
    </Card>
    <Card danger title="Reset stats" desc="Delete every pageview and event. Settings, goals and imports stay."
      action={<ConfirmButton class="btn btn-danger" label="Reset stats" title={`Reset all stats for ${domain}?`} body="Every pageview and event is deleted. This can't be undone." confirmLabel="Reset stats" onConfirm={() => api.resetStats(domain).then(() => toast('Stats reset'))} />} />
    <Card danger title="Delete site" desc="Remove the site, its stats and its settings. This can't be undone."
      action={<ConfirmButton class="btn btn-danger" label={`Delete ${domain}`} title={`Delete ${domain}?`} body="The site, all its stats, goals, imports and settings are deleted for everyone." confirmLabel="Delete site" onConfirm={() => api.remove(domain).then(() => navigate('/sites', true))} />} />
  </>;
}
