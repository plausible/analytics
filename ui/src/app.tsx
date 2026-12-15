import { useEffect, useState } from 'preact/hooks';
import { auth, setCsrf, type Me } from './lib/api';
import { match, navigate, useLocation } from './lib/router';
import { setTheme, themeForcedByUrl } from './lib/theme';
import { Toaster, setAvatar, setUser } from './components/ui';
import { Dashboard } from './pages/Dashboard';
import { Sites } from './pages/Sites';
import { Account } from './pages/Account';
import { SiteSettings } from './pages/settings/SiteSettings';
import { Activate, ForgotPassword, Login, Register, ResetPassword } from './pages/Auth';

const PUBLIC = ['/login', '/register', '/password/request-reset', '/password/reset'];
const initialsOf = (m?: Me | null) => (m?.name || m?.email || '?').split(/[\s@.]+/).filter(Boolean).slice(0, 2).map((p) => p[0]!.toUpperCase()).join('');

export function App() {
  const { path } = useLocation();
  const [me, setMe] = useState<Me | null | undefined>(undefined);
  const loadMe = () => auth.me().then((m) => { setMe(m); setCsrf(m.csrf); setAvatar(m.avatar_url || null); setUser({ name: m.name, email: m.email }); if (m.theme && !themeForcedByUrl) setTheme(m.theme); }).catch(() => setMe(null));
  useEffect(() => { loadMe(); }, []);
  useEffect(() => { const f = () => { loadMe(); navigate('/settings/security', true); }; window.addEventListener('pl:force2fa', f); return () => window.removeEventListener('pl:force2fa', f); }, []);

  const isPublic = PUBLIC.includes(path);
  const sharedMatch = match('/share/:domain', path);
  useEffect(() => {
    if (me === undefined) return;
    if (me && isPublic) navigate('/sites', true);
    else if (me && me.email_verified === false && path !== '/activate') navigate('/activate', true);
    else if (!me && !isPublic && !sharedMatch && (path === '/' || path.startsWith('/sites') || path.startsWith('/settings') || path === '/activate' || /\/settings(\/|$)/.test(path)))
      navigate('/login?return_to=' + encodeURIComponent(path), true);
    else if (me && me.must_enable_2fa && path !== '/settings/security' && path !== '/settings/team') navigate('/settings/security', true);
    else if (me && path === '/') navigate('/sites', true);
  }, [me, path]);

  if (me === undefined) return <div aria-busy="true" style={{ minHeight: '100vh' }} />;
  const initials = initialsOf(me);
  let page;
  let m: Record<string, string> | null = null;
  if (path === '/login') page = <Login onAuthed={() => loadMe()} />;
  else if (path === '/register') page = <Register />;
  else if (path === '/activate') page = <Activate me={me} />;
  else if (path === '/password/request-reset') page = <ForgotPassword />;
  else if (path === '/password/reset') page = <ResetPassword />;
  else if (!me && !sharedMatch && !/^\/[^/]+$/.test(path)) page = null;
  else if (path === '/sites' || path === '/sites/new') page = <Sites initials={initials} adding={path === '/sites/new'} />;
  else if (path === '/settings' || (m = match('/settings/:section', path))) page = me ? <Account me={me} section={m?.section || 'preferences'} initials={initials} onMe={setMe} /> : null;
  else if ((m = match('/share/:domain', path))) page = <Dashboard domain={m.domain} shared />;
  else if ((m = match('/:domain/settings', path) || match('/:domain/settings/:section', path) || match('/:domain/settings/:section/:sub', path))) page = <SiteSettings domain={m.domain} section={m.section || 'general'} initials={initials} />;
  else if ((m = match('/:domain', path))) page = <Dashboard domain={m.domain} initials={initials} shared={!me} />;
  else page = <NotFound />;
  return <>{page}<Toaster /></>;
}

function NotFound() {
  return <div class="page" style={{ alignItems: 'center', justifyContent: 'center', minHeight: '80vh', textAlign: 'center' }}>
    <h1 class="page-title">Page not found</h1><p class="muted">That address doesn't match anything here.</p><a class="btn" href="/sites">Go to your sites</a>
  </div>;
}
