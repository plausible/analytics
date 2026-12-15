import { useEffect, useState } from 'preact/hooks';
import { auth, teams, type Me, type Role, type Theme } from '../lib/api';
import { timeAgo } from '../lib/format';
import { useResource } from '../lib/hooks';
import { navigate } from '../lib/router';
import { getTheme, setTheme } from '../lib/theme';
import { Card, ConfirmButton, Dialog, ErrorNote, Field, Skeleton, Switch, SettingsLayout, toast } from '../components/ui';

const SECTIONS: [string, string][] = [['preferences', 'Preferences'], ['security', 'Security'], ['team', 'Team'], ['api-keys', 'API keys'], ['danger-zone', 'Danger zone']];

export function Account({ me, section, initials, onMe }: { me: Me; section: string; initials?: string; onMe: (m: Me) => void }) {
  const sec = SECTIONS.some((s) => s[0] === section) ? section : 'preferences';
  useEffect(() => { document.title = 'Account settings · Oxide Analytics'; }, []);
  return <SettingsLayout initials={initials} back={{ href: '/sites', label: 'Back to sites' }} title="Settings" sections={SECTIONS} current={sec} href={(k) => `/settings/${k}`}>
          {sec === 'preferences' && <Preferences me={me} onMe={onMe} />}
          {sec === 'security' && <Security me={me} onMe={onMe} />}
          {sec === 'team' && <Team me={me} onMe={onMe} />}
          {sec === 'api-keys' && <ApiKeys />}
          {sec === 'danger-zone' && <Danger />}
  </SettingsLayout>;
}

function Preferences({ me, onMe }: { me: Me; onMe: (m: Me) => void }) {
  const [name, setName] = useState(me.name);
  const [theme, setT] = useState<Theme>(getTheme());
  const pick = (t: Theme) => { setT(t); setTheme(t); auth.updateMe({ theme: t }).then(onMe).catch(() => {}); };
  return <>
    <Card title="Profile" desc="Your name shows to people you share sites with.">
      <form onSubmit={(e) => { e.preventDefault(); auth.updateMe({ name }).then((m) => { onMe(m); toast('Saved'); }).catch((x) => toast(x.message)); }} style={{ display: 'flex', flexWrap: 'wrap', gap: 12, alignItems: 'flex-end' }}>
        <div style={{ flex: '1 1 280px', maxWidth: 420 }}><Field label="Name"><input class="input" value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} /></Field></div>
        <button class="btn btn-primary" disabled={!name.trim() || name === me.name}>Save</button>
      </form>
    </Card>
    <Card title="Theme" desc="System follows your device setting.">
      <div role="radiogroup" aria-label="Theme" style={{ display: 'grid', gridTemplateColumns: 'repeat(3, minmax(0, 1fr))', gap: 12, maxWidth: 560 }}>
        {([['system', 'System', 'linear-gradient(90deg,#FFFFFF 50%,#131317 50%)', '#8F8F99'], ['light', 'Light', '#FFFFFF', '#16161B'], ['dark', 'Dark', '#131317', '#EDEDF1']] as [Theme, string, string, string][]).map(([k, l, bg, fg]) =>
          <button key={k} role="radio" aria-checked={theme === k} onClick={() => pick(k)} style={{ display: 'flex', flexDirection: 'column', gap: 10, padding: 10, border: `2px solid ${theme === k ? 'var(--accent)' : 'var(--line)'}`, borderRadius: 12, background: 'var(--card)', textAlign: 'left' }}>
            <span aria-hidden="true" style={{ height: 64, borderRadius: 8, background: bg, border: '1px solid var(--line)', display: 'flex', flexDirection: 'column', gap: 6, padding: 10 }}>
              <span style={{ width: '50%', height: 6, borderRadius: 3, background: fg }} /><span style={{ width: '80%', height: 6, borderRadius: 3, background: fg, opacity: 0.4 }} /><span style={{ width: '30%', height: 6, borderRadius: 3, background: '#6366F1' }} /></span>
            <span style={{ fontWeight: 500 }}>{l}</span>
          </button>)}
      </div>
    </Card>
  </>;
}

function Security({ me, onMe }: { me: Me; onMe: (m: Me) => void }) {
  const [dlg, setDlg] = useState<null | 'email' | 'password' | 'totp-on' | 'totp-off' | 'codes'>(null);
  const sessions = useResource(auth.sessions, []);
  const refreshMe = () => auth.me().then(onMe);
  return <>
    {me.must_enable_2fa && <div class="notice" role="alert" style={{ borderColor: 'var(--accent)' }}><strong style={{ fontWeight: 600 }}>Your team requires two-factor authentication.</strong> Turn it on below to keep using your sites.</div>}
    <section class="card" style={{ padding: '8px 24px' }}>
      <Row title="Email" sub={`${me.email}${me.email_verified === false ? ' · not verified' : ''}${me.previous_email ? ` · changed from ${me.previous_email}` : ''}`} action={<>{me.previous_email && <button class="btn btn-sm" onClick={() => auth.cancelEmailChange().then(onMe).catch((x) => toast(x.message))}>Undo change</button>}<button class="btn btn-sm" onClick={() => setDlg('email')}>Change email</button></>} />
      <Row title="Password" sub="Use a long phrase you don't use anywhere else." action={<button class="btn btn-sm" onClick={() => setDlg('password')}>Change password</button>} />
      <Row last title={<>Two-factor authentication <span class={'badge ' + (me.totp_enabled ? 'badge-good' : '')} style={{ marginLeft: 6 }}>{me.totp_enabled ? 'On' : 'Off'}</span></>} sub="A code from an authenticator app at every sign-in."
        action={me.totp_enabled ? <><button class="btn btn-sm" onClick={() => setDlg('codes')}>Recovery codes</button><button class="btn btn-sm" style={{ color: 'var(--bad)' }} onClick={() => setDlg('totp-off')}>Turn off</button></> : <button class="btn btn-sm btn-primary" onClick={() => setDlg('totp-on')}>Set up</button>} />
    </section>
    <Card title="Login sessions" desc="Devices that are signed in to your account." action={<button class="btn btn-sm" onClick={() => auth.logoutOthers().then(() => { sessions.refresh(); toast('Other sessions signed out'); })}>Log out other sessions</button>}>
      <ErrorNote error={sessions.error} />
      {!sessions.data ? (sessions.error ? null : <Skeleton rows={2} h={48} />) : <div>{sessions.data.map((s) => <div key={s.id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{s.device}</div><div class="sub">{[s.location, s.current ? 'active now' : timeAgo(s.last_used_at)].filter(Boolean).join(' · ')}</div></div>{s.current && <span class="badge badge-good">This device</span>}</div>)}</div>}
    </Card>
    {dlg === 'email' && <PwDialog title="Change email" fields={[['email', 'New email', 'email']]} onClose={() => setDlg(null)} submit={(v) => auth.changeEmail(v.email, v.password).then(refreshMe)} done="Email changed. Check your inbox for the verification code." />}
    {dlg === 'password' && <PwDialog title="Change password" fields={[['new', 'New password', 'password']]} onClose={() => setDlg(null)} submit={(v) => auth.changePassword(v.password, v.new)} done="Password changed." />}
    {dlg === 'totp-off' && <PwDialog title="Turn off two-factor" fields={[]} onClose={() => setDlg(null)} submit={(v) => auth.totpDisable(v.password).then(refreshMe)} done="Two-factor authentication is off." />}
    {dlg === 'codes' && <CodesDialog onClose={() => setDlg(null)} />}
    {dlg === 'totp-on' && <TotpSetup onClose={() => setDlg(null)} onDone={refreshMe} />}
  </>;
}
function Row({ title, sub, action, last }: { title: preact.ComponentChildren; sub: string; action: preact.ComponentChildren; last?: boolean }) {
  return <div class="row-flex" style={{ gap: 12, padding: '16px 0', borderBottom: last ? 0 : '1px solid var(--line2)' }}><div style={{ flex: 1, minWidth: 220 }}><div style={{ fontWeight: 600, display: 'flex', alignItems: 'center' }}>{title}</div><div class="muted">{sub}</div></div>{action}</div>;
}
function PwDialog({ title, fields, submit, onClose, done }: { title: string; fields: [string, string, 'email' | 'password' | 'text'][]; submit: (v: Record<string, string>) => Promise<unknown>; onClose: () => void; done: string }) {
  const [v, setV] = useState<Record<string, string>>({}); const [err, setErr] = useState<string | null>(null); const [busy, setBusy] = useState(false);
  const go = (e: Event) => { e.preventDefault(); setBusy(true); setErr(null); submit(v).then(() => { toast(done); onClose(); }).catch((x) => setErr(x.message)).finally(() => setBusy(false)); };
  return <Dialog title={title} onClose={onClose}><form onSubmit={go}><div class="dialog-body">
    {fields.map(([k, l, t]) => <Field key={k} label={l}><input class="input" type={t as 'text'} required autoFocus value={v[k] || ''} onInput={(e) => setV({ ...v, [k]: (e.target as HTMLInputElement).value })} /></Field>)}
    <Field label="Current password" error={err}><input class="input" type="password" autoComplete="current-password" required value={v.password || ''} onInput={(e) => setV({ ...v, password: (e.target as HTMLInputElement).value })} /></Field>
  </div><div class="dialog-foot"><button type="button" class="btn" onClick={onClose}>Cancel</button><button class="btn btn-primary" disabled={busy}>Confirm</button></div></form></Dialog>;
}
function CodesList({ codes }: { codes: string[] }) {
  return <><div class="code" style={{ display: 'grid', gridTemplateColumns: 'repeat(2, minmax(0, 1fr))', gap: '4px 24px' }}>{codes.map((c) => <span key={c}>{c}</span>)}</div>
    <div class="row-flex"><button class="btn btn-sm" onClick={() => navigator.clipboard?.writeText(codes.join('\n')).then(() => toast('Copied'))}>Copy</button>
      <button class="btn btn-sm" onClick={() => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([codes.join('\n')], { type: 'text/plain' })); a.download = 'recovery-codes.txt'; a.click(); }}>Download</button></div></>;
}
function CodesDialog({ onClose }: { onClose: () => void }) {
  const [pw, setPw] = useState(''); const [codes, setCodes] = useState<string[] | null>(null); const [err, setErr] = useState<string | null>(null);
  return <Dialog title="Recovery codes" onClose={onClose}><div class="dialog-body">
    {codes ? <><p class="muted" style={{ margin: 0 }}>New codes. The old ones no longer work. Keep these somewhere safe.</p><CodesList codes={codes} /></> :
      <form onSubmit={(e) => { e.preventDefault(); auth.recoveryCodes(pw).then((r) => setCodes(r.recovery_codes)).catch((x) => setErr(x.message)); }} style={{ display: 'flex', flexDirection: 'column', gap: 16 }}>
        <p class="muted" style={{ margin: 0 }}>Making new codes replaces your current ones.</p>
        <Field label="Current password" error={err}><input class="input" type="password" required autoFocus value={pw} onInput={(e) => setPw((e.target as HTMLInputElement).value)} /></Field>
        <div><button class="btn btn-primary">Make new codes</button></div></form>}
  </div></Dialog>;
}
function TotpSetup({ onClose, onDone }: { onClose: () => void; onDone: () => void }) {
  const setup = useResource(auth.totpSetup, []);
  const [code, setCode] = useState(''); const [codes, setCodes] = useState<string[] | null>(null); const [err, setErr] = useState<string | null>(null);
  return <Dialog title="Set up two-factor" onClose={onClose}><div class="dialog-body">
    {codes ? <><p class="muted" style={{ margin: 0 }}>Two-factor is on. Save these recovery codes: each one works once if you lose your device.</p><CodesList codes={codes} /><div><button class="btn btn-primary" onClick={onClose}>Done</button></div></> : <>
      <ErrorNote error={setup.error} />
      <p class="muted" style={{ margin: 0 }}>Add this key to your authenticator app (1Password, Google Authenticator, Aegis…), or open the link on your phone.</p>
      {setup.data ? <><div class="code" style={{ letterSpacing: '.08em' }}>{setup.data.secret.replace(/(.{4})/g, '$1 ').trim()}</div><a href={setup.data.otpauth_uri}>Open in authenticator app</a></> : <Skeleton h={48} />}
      <form onSubmit={(e) => { e.preventDefault(); auth.totpEnable(code.trim()).then((r) => { setCodes(r.recovery_codes); onDone(); }).catch((x) => setErr(x.message)); }} style={{ display: 'flex', gap: 8, alignItems: 'flex-end', flexWrap: 'wrap' }}>
        <div style={{ flex: 1, minWidth: 200 }}><Field label="Code from the app" error={err}><input class="input" inputMode="numeric" autoComplete="one-time-code" maxLength={6} value={code} onInput={(e) => setCode((e.target as HTMLInputElement).value)} /></Field></div>
        <button class="btn btn-primary" disabled={code.trim().length !== 6}>Turn on</button>
      </form></>}
  </div></Dialog>;
}

function ApiKeys() {
  const keys = useResource(auth.apiKeys, []);
  const [creating, setCreating] = useState(false); const [name, setName] = useState(''); const [fresh, setFresh] = useState<string | null>(null);
  return <Card title="API keys" desc="For the Stats API and Sites API. A key can read every site you can see." action={<button class="btn btn-primary" onClick={() => setCreating(true)}>New API key</button>}>
    {fresh && <div class="notice notice-accent" style={{ flexDirection: 'column', alignItems: 'stretch', gap: 8 }}><strong>Copy this key now. It won't be shown again.</strong>
      <div class="row-flex"><code class="code" style={{ flex: 1, padding: '10px 12px', background: 'var(--card)', color: 'var(--ink)', border: '1px solid var(--line)' }}>{fresh}</code><button class="btn btn-sm" onClick={() => navigator.clipboard?.writeText(fresh).then(() => toast('Copied'))}>Copy</button></div></div>}
    <ErrorNote error={keys.error} />
    {!keys.data ? (keys.error ? null : <Skeleton rows={2} h={48} />) : keys.data.length === 0 ? <div class="empty">No API keys yet.</div> :
      <div>{keys.data.map((k) => <div key={k.id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{k.name}</div><div class="sub" style={{ fontFamily: 'var(--mono)' }}>{k.key_prefix}…</div></div>
        <span class="muted" style={{ fontSize: 13 }}>Created {timeAgo(k.inserted_at)} · used {timeAgo(k.last_used_at)}</span>
        <ConfirmButton label="Revoke" title="Revoke this key?" body={<>Anything using “{k.name}” stops working right away.</>} confirmLabel="Revoke key" onConfirm={() => auth.deleteApiKey(k.id).then(keys.refresh)} /></div>)}</div>}
    {creating && <Dialog title="New API key" onClose={() => setCreating(false)}><form onSubmit={(e) => { e.preventDefault(); auth.createApiKey(name).then((r) => { setFresh(r.key); setCreating(false); setName(''); keys.refresh(); }).catch((x) => toast(x.message)); }}>
      <div class="dialog-body"><Field label="Name" hint="So you know where it's used, like Grafana or CI."><input class="input" required autoFocus value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} /></Field></div>
      <div class="dialog-foot"><button type="button" class="btn" onClick={() => setCreating(false)}>Cancel</button><button class="btn btn-primary">Create key</button></div></form></Dialog>}
  </Card>;
}

function Danger() {
  const [open, setOpen] = useState(false); const [pw, setPw] = useState(''); const [err, setErr] = useState<string | null>(null);
  return <Card danger title="Delete account" desc="Removes your account and every site you own, with all their stats. Sites you were invited to stay with their owners."
    action={<button class="btn btn-danger" onClick={() => setOpen(true)}>Delete my account</button>}>
    {open && <Dialog title="Delete your account?" onClose={() => setOpen(false)}><form onSubmit={(e) => { e.preventDefault(); auth.deleteAccount(pw).then(() => navigate('/login', true)).catch((x) => setErr(x.message)); }}>
      <div class="dialog-body"><p style={{ margin: 0 }}>This can't be undone. Every site you own and its stats are deleted.</p>
        <Field label="Current password" error={err}><input class="input" type="password" required autoFocus value={pw} onInput={(e) => setPw((e.target as HTMLInputElement).value)} /></Field></div>
      <div class="dialog-foot"><button type="button" class="btn" onClick={() => setOpen(false)}>Cancel</button><button class="btn btn-danger">Delete account</button></div></form></Dialog>}
  </Card>;
}

const TEAM_ROLES: Role[] = ['admin', 'editor', 'viewer', 'billing'];
function Team({ me, onMe }: { me: Me; onMe: (m: Me) => void }) {
  const [f2aOff, setF2aOff] = useState(false);
  const team = me.teams?.[0];
  const members = useResource(() => team ? teams.members(team.identifier) : Promise.resolve(undefined), [team?.identifier]);
  const [name, setName] = useState(team?.name || '');
  const [inviting, setInviting] = useState(false); const [email, setEmail] = useState(''); const [role, setRole] = useState<Role>('viewer'); const [err, setErr] = useState<string | null>(null);
  if (!team) return <Card title="Team" desc="You're not in a team yet. Adding your first site creates one." />;
  const canManage = team.role === 'owner' || team.role === 'admin';
  return <>
    <Card title="Team name" desc="Shown to people you invite.">
      <form onSubmit={(e) => { e.preventDefault(); teams.update(team.identifier, name).then(() => toast('Saved')).catch((x) => toast(x.message)); }} style={{ display: 'flex', flexWrap: 'wrap', gap: 12, alignItems: 'flex-end' }}>
        <div style={{ flex: '1 1 280px', maxWidth: 420 }}><Field label="Name"><input class="input" disabled={!canManage} value={name} onInput={(e) => setName((e.target as HTMLInputElement).value)} /></Field></div>
        {canManage && <button class="btn btn-primary" disabled={!name.trim() || name === team.name}>Save</button>}
      </form>
    </Card>
    <Card title="Require two-factor authentication" desc={<>Every member must turn on 2FA. Members without it are emailed and can't use team sites until they do.{canManage && !me.totp_enabled && !team.force_2fa && <> You'll be asked to set it up for yourself too.</>}</>}
      action={canManage ? <Switch label="Require two-factor authentication" checked={!!team.force_2fa} onChange={(on) => on
        ? teams.force2fa(team.identifier, true).then(() => auth.me().then(onMe)).then(() => toast('Two-factor is now required')).catch((x) => toast(x.message))
        : setF2aOff(true)} /> : <span class={'badge ' + (team.force_2fa ? 'badge-good' : '')}>{team.force_2fa ? 'Required' : 'Optional'}</span>} />
    {f2aOff && <PwDialog title="Stop requiring two-factor" fields={[]} onClose={() => setF2aOff(false)} submit={(v) => teams.force2fa(team.identifier, false, v.password).then(() => auth.me().then(onMe))} done="Two-factor is optional again" />}
    <Card title="Team members" desc="Members see every site in the team. Admins can manage settings and people." action={canManage && <button class="btn btn-primary" onClick={() => setInviting(true)}>Invite member</button>}>
      <ErrorNote error={members.error} />
      {!members.data ? (members.error ? null : <Skeleton rows={3} h={48} />) : <div>
        {members.data.members.map((m) => <div key={m.user_id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{m.name || m.email}{m.user_id === me.id ? ' (you)' : ''}</div><div class="sub">{m.email}</div></div>
          {m.role === 'owner' || !canManage ? <span class="badge" style={{ textTransform: 'capitalize' }}>{m.role}</span> : <>
            <select class="select" aria-label={`Role for ${m.email}`} value={m.role} onChange={(e) => teams.updateMember(team.identifier, m.user_id, (e.target as HTMLSelectElement).value as Role).then(members.refresh).catch((x) => toast(x.message))} style={{ width: 120, height: 32 }}>{TEAM_ROLES.map((r) => <option key={r} value={r}>{r[0].toUpperCase() + r.slice(1)}</option>)}</select>
            <ConfirmButton label="Remove" title={`Remove ${m.email}?`} body="They lose access to every team site." confirmLabel="Remove" onConfirm={() => teams.removeMember(team.identifier, m.user_id).then(members.refresh)} /></>}
        </div>)}
        {members.data.invitations.map((i) => <div key={i.invitation_id} class="list-row"><div class="main"><div style={{ fontWeight: 500 }}>{i.email}</div><div class="sub">Invited {timeAgo(i.inserted_at)} as {i.role}</div></div>
          <span class="badge badge-accent">Pending</span>
          {canManage && <ConfirmButton label="Cancel" title={`Cancel the invitation to ${i.email}?`} body="The link in their email stops working." confirmLabel="Cancel invitation" onConfirm={() => teams.cancelInvitation(team.identifier, i.invitation_id).then(members.refresh)} />}</div>)}
      </div>}
      {inviting && <Dialog title="Invite to team" onClose={() => setInviting(false)}><form onSubmit={(e) => { e.preventDefault(); setErr(null); teams.invite(team.identifier, { email, role }).then(() => { setInviting(false); setEmail(''); members.refresh(); toast('Invitation sent'); }).catch((x) => setErr(x.message)); }}>
        <div class="dialog-body"><Field label="Email" error={err}><input class="input" type="email" required autoFocus value={email} onInput={(e) => setEmail((e.target as HTMLInputElement).value)} /></Field>
          <Field label="Role"><select class="select" value={role} onChange={(e) => setRole((e.target as HTMLSelectElement).value as Role)}>{TEAM_ROLES.map((r) => <option key={r} value={r}>{r[0].toUpperCase() + r.slice(1)}</option>)}</select></Field></div>
        <div class="dialog-foot"><button type="button" class="btn" onClick={() => setInviting(false)}>Cancel</button><button class="btn btn-primary">Send invitation</button></div></form></Dialog>}
    </Card>
  </>;
}
