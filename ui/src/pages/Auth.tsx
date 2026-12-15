import type { ComponentChildren } from 'preact';
import { useEffect, useState } from 'preact/hooks';
import { auth, setCsrf, type Me } from '../lib/api';
import { Link, navigate, useLocation } from '../lib/router';
import { useResource } from '../lib/hooks';
import { Field, Footer, Icon, TopBar } from '../components/ui';

/** CE's auth pages: the layout header, then a centred "focus box" card (components/generic.ex focus_box). */
function Shell({ children, title }: { children: ComponentChildren; title: string }) {
  useEffect(() => { document.title = title + ' · Oxide Analytics'; }, [title]);
  return <div class="flex flex-col min-h-screen bg-gray-50 dark:bg-gray-950">
    <TopBar />
    <main class="flex-1 px-4">
      <div class="bg-white w-full max-w-lg mx-auto dark:bg-gray-900 text-gray-900 dark:text-gray-100 shadow-md rounded-md mt-12">
        <div class="p-8 flex flex-col gap-5">{children}</div>
      </div>
    </main>
    <Footer />
  </div>;
}
const H = ({ t, sub }: { t: string; sub: ComponentChildren }) => <div>
  <h2 class="text-lg font-medium text-gray-900 dark:text-gray-100 leading-7 m-0">{t}</h2>
  {sub && <div class="text-sm mt-2 leading-6 text-gray-500 dark:text-gray-400">{sub}</div>}
</div>;
const Err = ({ e }: { e: string | null }) => e ? <div class="notice notice-error" role="alert" style={{ padding: '10px 14px' }}>{e}</div> : null;
const inputVal = (e: Event) => (e.target as HTMLInputElement).value;

export function Login({ onAuthed }: { onAuthed: (m?: Me) => void }) {
  const { search } = useLocation();
  const [email, setEmail] = useState(''); const [pw, setPw] = useState('');
  const [step, setStep] = useState<'pw' | 'totp' | 'recovery'>('pw');
  const [code, setCode] = useState(''); const [remember, setRemember] = useState(false);
  const [err, setErr] = useState<string | null>(null); const [busy, setBusy] = useState(false);
  const done = (m?: Me) => { setCsrf(m?.csrf); onAuthed(m); navigate(search.get('return_to') || '/sites', true); };
  const submit = async (e: Event) => {
    e.preventDefault(); setErr(null); setBusy(true);
    try {
      if (step === 'pw') { const r = await auth.login(email, pw); if (r.totp_required) { setStep('totp'); setCode(''); } else done(r); }
      else done(await auth.totpVerify(code.replace(/\s/g, ''), step === 'recovery', remember));
    } catch (x) { setErr((x as Error).message); } finally { setBusy(false); }
  };
  if (step !== 'pw') return <Shell title="Two-factor check"><form onSubmit={submit} style={{ display: 'flex', flexDirection: 'column', gap: 20 }}>
    <H t="Two-factor check" sub={step === 'totp' ? 'Enter the 6-digit code from your authenticator app.' : 'Enter one of the recovery codes you saved.'} />
    <Err e={err} />
    <Field label={step === 'totp' ? 'Code' : 'Recovery code'}><input class="input display" autoFocus inputMode={step === 'totp' ? 'numeric' : 'text'} autoComplete="one-time-code" maxLength={step === 'totp' ? 7 : 20} value={code} onInput={(e) => setCode(inputVal(e))}
      style={{ height: 52, fontSize: 22, letterSpacing: step === 'totp' ? '0.4em' : '0.05em', textAlign: 'center', fontWeight: 600 }} /></Field>
    {step === 'totp' && <label class="row-flex" style={{ gap: 8, cursor: 'pointer' }}><input type="checkbox" checked={remember} onChange={() => setRemember(!remember)} style={{ accentColor: 'var(--accent)', margin: 0 }} />Trust this device for 30 days</label>}
    <button class="btn btn-primary btn-lg" disabled={busy || code.length < 6}>{busy ? 'Checking…' : 'Verify and continue'}</button>
    <p class="muted" style={{ margin: 0, textAlign: 'center' }}>{step === 'totp' ? 'Lost your device? ' : 'Have your device? '}<button type="button" class="link-btn" onClick={() => { setStep(step === 'totp' ? 'recovery' : 'totp'); setCode(''); }}>{step === 'totp' ? 'Use a recovery code' : 'Use the app code'}</button></p>
  </form></Shell>;
  return <Shell title="Sign in"><form onSubmit={submit} style={{ display: 'flex', flexDirection: 'column', gap: 20 }}>
    <H t="Enter your account credentials" sub="" />
    <Err e={err} />
    <Field label="Email"><input class="input" type="email" autoComplete="email" required autoFocus value={email} onInput={(e) => setEmail(inputVal(e))} style={{ height: 44 }} /></Field>
    <label class="field"><span style={{ display: 'flex', justifyContent: 'space-between' }}>Password<Link href="/password/request-reset" style={{ fontWeight: 500 }}>Forgot password?</Link></span>
      <input class="input" type="password" autoComplete="current-password" required value={pw} onInput={(e) => setPw(inputVal(e))} style={{ height: 44 }} /></label>
    <button class="btn btn-primary btn-lg" disabled={busy}>{busy ? 'Signing in…' : 'Sign in'}</button>
    <p class="muted" style={{ margin: 0, textAlign: 'center' }}>New here? <Link href="/register">Create an account</Link></p>
  </form></Shell>;
}

function strength(pw: string) { let s = 0; if (pw.length >= 8) s++; if (pw.length >= 12) s++; if (/\d/.test(pw) && /[a-z]/i.test(pw)) s++; if (/[^a-z0-9]/i.test(pw)) s++; return s; }
function PasswordField({ value, onInput, label = 'Password' }: { value: string; onInput: (v: string) => void; label?: string }) {
  const sc = strength(value);
  return <label class="field">{label}<input class="input" type="password" autoComplete="new-password" required minLength={12} value={value} onInput={(e) => onInput(inputVal(e))} style={{ height: 44 }} />
    <span aria-hidden="true" style={{ display: 'grid', gridTemplateColumns: 'repeat(4, minmax(0, 1fr))', gap: 4 }}>{[1, 2, 3, 4].map((n) => <span key={n} style={{ height: 4, borderRadius: 4, background: sc >= n ? (sc >= 3 ? 'var(--good)' : 'var(--accent)') : 'var(--line)' }} />)}</span>
    <span class="hint">{value ? ['Too short', 'Weak', 'Okay', 'Strong', 'Very strong'][sc] : 'At least 12 characters. A long phrase beats symbols.'}</span></label>;
}

export function Register() {
  const cfg = useResource(() => auth.config().catch(() => null), []);
  const invited = new URLSearchParams(location.search).has('invitation_id');
  if (cfg.data && !cfg.data.first_launch && (cfg.data.registration === 'closed' || (cfg.data.registration === 'invite_only' && !invited))) return <Shell title="Registration closed"><H t="Registration is closed" sub={cfg.data.registration === 'invite_only' ? 'This server only takes new accounts by invitation. Ask a site owner to invite you.' : 'This server isn’t taking new accounts.'} /><Link class="btn btn-lg" href="/login" style={{ textDecoration: 'none' }}>Sign in</Link></Shell>;
  return <RegisterForm firstLaunch={!!cfg.data?.first_launch} />;
}
function RegisterForm({ firstLaunch }: { firstLaunch: boolean }) {
  const [name, setName] = useState(''); const [email, setEmail] = useState(''); const [pw, setPw] = useState('');
  const [err, setErr] = useState<string | null>(null); const [busy, setBusy] = useState(false);
  const submit = async (e: Event) => {
    e.preventDefault(); setErr(null); setBusy(true);
    try { const r = await auth.register({ name, email, password: pw, invitation_id: new URLSearchParams(location.search).get('invitation_id') || undefined }); location.assign(r.email_verified === false ? '/activate' : '/sites/new'); }
    catch (x) { setErr((x as Error).message); } finally { setBusy(false); }
  };
  return <Shell title="Create account"><form onSubmit={submit} style={{ display: 'flex', flexDirection: 'column', gap: 18 }}>
    <H t={firstLaunch ? 'Set up your server' : 'Create your account'} sub={firstLaunch ? 'This first account owns the server. You can invite others later.' : 'Track your first site in about a minute.'} />
    <Err e={err} />
    <Field label="Full name"><input class="input" autoComplete="name" required autoFocus value={name} onInput={(e) => setName(inputVal(e))} style={{ height: 44 }} /></Field>
    <Field label="Email"><input class="input" type="email" autoComplete="email" required value={email} onInput={(e) => setEmail(inputVal(e))} style={{ height: 44 }} /></Field>
    <PasswordField value={pw} onInput={setPw} />
    <button class="btn btn-primary btn-lg" disabled={busy || strength(pw) < 2}>{busy ? 'Creating…' : 'Create account'}</button>
    <p class="muted" style={{ margin: 0, textAlign: 'center' }}>Have an account? <Link href="/login">Sign in</Link></p>
  </form></Shell>;
}

export function Activate({ me }: { me?: Me | null }) {
  const [code, setCode] = useState(''); const [err, setErr] = useState<string | null>(null); const [sent, setSent] = useState(false); const [busy, setBusy] = useState(false);
  const submit = async (e: Event) => { e.preventDefault(); setBusy(true); setErr(null); try { await auth.verifyEmail(code.trim()); location.assign('/sites/new'); } catch (x) { setErr((x as Error).message); } finally { setBusy(false); } };
  return <Shell title="Verify your email"><form onSubmit={submit} style={{ display: 'flex', flexDirection: 'column', gap: 20 }}>
    <H t="Verify your email" sub={<>We sent a 4-digit code to {me?.email || 'your email'}. Enter it to activate your account.</>} />
    <Err e={err} />
    <Field label="Code"><input class="input display" autoFocus inputMode="numeric" autoComplete="one-time-code" maxLength={4} value={code} onInput={(e) => setCode(inputVal(e))} style={{ height: 52, fontSize: 22, letterSpacing: '0.5em', textAlign: 'center', fontWeight: 600 }} /></Field>
    <button class="btn btn-primary btn-lg" disabled={busy || code.trim().length < 4}>Activate account</button>
    <p class="muted" style={{ margin: 0, textAlign: 'center' }}>{sent ? 'A new code is on its way.' : <>No email? <button type="button" class="link-btn" onClick={() => auth.resendVerification().then(() => setSent(true)).catch((x) => setErr(x.message))}>Send a new code</button></>}</p>
  </form></Shell>;
}

export function ForgotPassword() {
  const [email, setEmail] = useState(''); const [sent, setSent] = useState(false); const [err, setErr] = useState<string | null>(null);
  if (sent) return <Shell title="Check your email"><span aria-hidden="true" class="cc" style={{ width: 44, height: 44, borderRadius: 12, background: 'var(--soft)', color: 'var(--accent-ink)', border: 0 }}><Icon name="mail" size={20} /></span>
    <H t="Check your email" sub={<>If an account exists for {email}, a reset link is on its way. It works for one hour.</>} /><p style={{ margin: 0 }}><Link href="/login">Back to sign in</Link></p></Shell>;
  return <Shell title="Reset password"><form onSubmit={(e) => { e.preventDefault(); auth.requestReset(email).then(() => setSent(true)).catch((x) => setErr(x.message)); }} style={{ display: 'flex', flexDirection: 'column', gap: 20 }}>
    <H t="Reset your password" sub="We'll email you a link to choose a new one." />
    <Err e={err} />
    <Field label="Email"><input class="input" type="email" required autoFocus value={email} onInput={(e) => setEmail(inputVal(e))} style={{ height: 44 }} /></Field>
    <button class="btn btn-primary btn-lg">Send reset link</button>
    <p style={{ margin: 0, textAlign: 'center' }}><Link href="/login">Back to sign in</Link></p>
  </form></Shell>;
}

export function ResetPassword() {
  const { search } = useLocation(); const token = search.get('token') || '';
  const [pw, setPw] = useState(''); const [err, setErr] = useState<string | null>(null); const [done, setDone] = useState(false);
  if (done) return <Shell title="Password changed"><H t="Password changed" sub="You can sign in with your new password now." /><Link class="btn btn-primary btn-lg" href="/login" style={{ textDecoration: 'none' }}>Sign in</Link></Shell>;
  return <Shell title="Choose a new password"><form onSubmit={(e) => { e.preventDefault(); auth.confirmReset(token, pw).then(() => setDone(true)).catch((x) => setErr(x.message)); }} style={{ display: 'flex', flexDirection: 'column', gap: 20 }}>
    <H t="Choose a new password" sub="This signs you out everywhere else." />
    <Err e={token ? err : 'This reset link is missing its token. Request a new one.'} />
    <PasswordField label="New password" value={pw} onInput={setPw} />
    <button class="btn btn-primary btn-lg" disabled={!token || strength(pw) < 2}>Save password</button>
  </form></Shell>;
}
