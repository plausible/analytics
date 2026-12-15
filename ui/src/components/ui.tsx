import type { ComponentChildren } from 'preact';
import { useEffect, useState } from 'preact/hooks';
import { Link, navigate } from '../lib/router';
import { getTheme, isDark, setTheme } from '../lib/theme';
import { auth } from '../lib/api';

const P: Record<string, string> = {
  chevron: 'm7 10 5 5 5-5', x: 'M6 6l12 12M18 6 6 18', plus: 'M12 5v14M5 12h14', back: 'M19 12H5M11 6l-6 6 6 6', arrow: 'M5 12h14M13 6l6 6-6 6',
  filter: 'M4 6h16M7 12h10M10 18h4', search: 'M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14zM20 20l-3.5-3.5', moon: 'M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z',
  sun: 'M12 4V2M12 22v-2M4 12H2M22 12h-2M5.6 5.6 4.2 4.2M19.8 19.8l-1.4-1.4M5.6 18.4l-1.4 1.4M19.8 4.2l-1.4 1.4M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8z',
  calendar: 'M3 5h18v16H3zM3 10h18M8 3v4M16 3v4', layers: 'M12 3 3 8l9 5 9-5-9-5zM3 13l9 5 9-5', trash: 'M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3',
  upload: 'M12 16V4M7 9l5-5 5 5M4 20h16', download: 'M12 4v12M7 11l5 5 5-5M4 20h16', chart: 'M4 20V10M10 20V4M16 20v-7M22 20H2', mail: 'M4 6h16v12H4zM4 7l8 6 8-6',
  check: 'M5 12l5 5 9-10', gear: 'M12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6zM19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-2.8 1.2V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-2.9-1.2l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0-1.2-2.9H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.2-2.9l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1A1.7 1.7 0 0 0 10 3.1V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 2.9 1.2l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0 1.2 2.9H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z',
  copy: 'M9 9h11v11H9zM5 15H4V4h11v1', info: 'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 11v5M12 8h.01', external: 'M14 4h6v6M20 4l-9 9M19 14v6H4V5h6', expand: 'M4 9V4h5M20 15v5h-5M4 4l6 6M20 20l-6-6',
};
export function Icon({ name, size = 16, stroke = 1.8 }: { name: keyof typeof P | string; size?: number; stroke?: number }) {
  return <svg aria-hidden="true" width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width={stroke} stroke-linecap="round" stroke-linejoin="round"><path d={P[name]} /></svg>;
}

export function ThemeToggle() {
  const [, force] = useState(0);
  return <button class="btn btn-icon" aria-label={isDark() ? 'Switch to light theme' : 'Switch to dark theme'} onClick={() => {
    const next = isDark() ? 'light' : 'dark'; setTheme(next); force((n) => n + 1);
    auth.updateMe({ theme: next }).catch(() => {});
  }}><Icon name={isDark() ? 'sun' : 'moon'} /></button>;
}
export { getTheme };

let avatarUrl: string | null = null;
let avatarFailed = false;
/** Set once /api/auth/me loads; the top bar shows the Gravatar instead of initials when there is one. */
export function setAvatar(url: string | null) { if (url !== avatarUrl) avatarFailed = false; avatarUrl = url; }

/** Oxide Analytics mark: an "O" with a live data point breaking out of it. Colours follow the theme. */
export function Logo({ size = 28 }: { size?: number }) {
  return <svg class="logo" width={size} height={size} viewBox="0 0 48 48" aria-hidden="true">
    <rect width="48" height="48" rx="12" fill="#4F46E5" />
    <path d="M34.49 23.45A10.5 10.5 0 1 1 24.55 13.51" fill="none" stroke="#fff" stroke-width="4.5" stroke-linecap="round" />
    <circle cx="31.42" cy="16.58" r="3" fill="#fff" />
  </svg>;
}

let currentUser: { name: string; email: string } | null = null;
/** Set once /api/auth/me loads, for the header's account menu. */
export function setUser(u: { name: string; email: string } | null) { currentUser = u; }

/** CE's layout header (_header.html.heex): logo on the left, the account menu on the right. */
export function TopBar({ initials }: { children?: ComponentChildren; initials?: string }) {
  const [, setBroken] = useState(false);
  const [open, setOpen] = useState(false);
  useEffect(() => {
    if (!open) return;
    const f = (e: MouseEvent) => { if (!(e.target as HTMLElement).closest('[data-user-menu]')) setOpen(false); };
    document.addEventListener('mousedown', f); return () => document.removeEventListener('mousedown', f);
  }, [open]);
  const item = 'block px-3.5 py-1.5 text-sm text-gray-700 dark:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-700 hover:text-gray-900 dark:hover:text-gray-100 rounded-md';
  return <nav class="relative z-20 py-8">
    <div class="container print:max-w-full">
      <nav class="relative flex items-center justify-between sm:h-10 md:justify-center">
        <div class="flex items-center flex-1 md:absolute md:inset-y-0 md:left-0">
          <Link href="/sites" aria-label="Oxide Analytics, all sites" class="flex items-center gap-2 no-underline hover:no-underline"><Logo size={28} /><span class="text-lg font-bold tracking-tight text-gray-900 dark:text-gray-100">Oxide</span></Link>
        </div>
        {initials && <div class="absolute inset-y-0 right-0 flex items-center justify-end">
          <div class="relative" data-user-menu>
            <button class="flex items-center gap-2 pl-3 pr-1.5 py-2 rounded-md transition-colors duration-150 hover:bg-gray-100 dark:hover:bg-gray-800" aria-haspopup="menu" aria-expanded={open} onClick={() => setOpen(!open)}>
              <span class="hidden md:block text-sm font-medium truncate dark:text-gray-100">{currentUser?.name}</span>
              {avatarUrl && !avatarFailed ? <img src={avatarUrl} alt="" class="-my-0.5 w-7 rounded-full" onError={() => { avatarFailed = true; setBroken(true); }} />
                : <span class="-my-0.5 w-7 h-7 rounded-full bg-gray-200 dark:bg-gray-700 text-xs font-semibold flex items-center justify-center text-gray-700 dark:text-gray-200">{initials}</span>}
            </button>
            {open && <div class="absolute right-0 mt-2 w-60 origin-top-right flex flex-col gap-0.5 p-1.5 rounded-md shadow-lg bg-white dark:bg-gray-800 ring-1 ring-black/5 z-50" role="menu">
              <div class="px-3.5 py-1.5"><div class="text-xs text-gray-500 dark:text-gray-400">Signed in as</div><p class="truncate font-medium text-gray-900 dark:text-gray-100 text-sm m-0">{currentUser?.email}</p></div>
              <div class="my-1 border-gray-200 dark:border-gray-700 border-b" />
              <Link class={item} href="/settings" onClick={() => setOpen(false)}>Account settings</Link>
              <Link class={item} href="/sites" onClick={() => setOpen(false)}>Sites</Link>
              <button class={item + ' text-left'} onClick={() => { const next = isDark() ? 'light' : 'dark'; setTheme(next); auth.updateMe({ theme: next }).catch(() => {}); setOpen(false); }}>{isDark() ? 'Light mode' : 'Dark mode'}</button>
              <a class={item} href="https://github.com/dallergy/plausible-rust" target="_blank" rel="noreferrer">Help center</a>
              <div class="my-1 border-gray-200 dark:border-gray-700 border-b" />
              <button class={item + ' text-left'} onClick={() => auth.logout().finally(() => location.assign('/login'))}>Log out</button>
            </div>}
          </div>
        </div>}
      </nav>
    </div>
  </nav>;
}

/** CE's layout footer (_footer.html.heex), slimmed to what applies to a self-hosted install. */
export function Footer() {
  return <div class="mt-24 bg-gray-800 dark:bg-gray-900 print:hidden">
    <div class="container px-4 py-12 sm:px-6 lg:py-16 lg:px-8">
      <div class="xl:grid xl:grid-cols-3 xl:gap-8">
        <div class="my-8 xl:my-0">
          <h4 class="font-semibold tracking-wider text-gray-300 leading-5 flex items-center gap-2"><Logo size={24} /><span class="text-white text-base">Oxide Analytics</span></h4>
          <p class="mt-4 text-base text-gray-400 leading-6">This dashboard is running on self-managed infrastructure. Oxide Analytics is a Rust and Postgres rewrite of Plausible Community Edition, licensed under the AGPL.</p>
        </div>
        <div class="grid grid-cols-2 gap-8 xl:col-span-2">
          <div>
            <h4 class="text-sm font-semibold tracking-wider text-gray-400 uppercase leading-5">Getting started</h4>
            <ul class="mt-4 list-none p-0">
              <li><Link href="/sites" class="text-base text-gray-300 leading-6 hover:text-white">Your sites</Link></li>
              <li class="mt-4"><Link href="/sites/new" class="text-base text-gray-300 leading-6 hover:text-white">Add a website</Link></li>
              <li class="mt-4"><Link href="/settings" class="text-base text-gray-300 leading-6 hover:text-white">Account settings</Link></li>
            </ul>
          </div>
          <div>
            <h4 class="text-sm font-semibold tracking-wider text-gray-400 uppercase leading-5">Project</h4>
            <ul class="mt-4 list-none p-0">
              <li><a href="https://github.com/dallergy/plausible-rust" class="text-base text-gray-300 leading-6 hover:text-white">Source code</a></li>
              <li class="mt-4"><a href="https://github.com/dallergy/plausible-rust/issues" class="text-base text-gray-300 leading-6 hover:text-white">Report an issue</a></li>
            </ul>
          </div>
        </div>
      </div>
    </div>
  </div>;
}

export function Switch({ checked, onChange, label, disabled }: { checked: boolean; onChange: (v: boolean) => void; label: string; disabled?: boolean }) {
  return <button type="button" class="switch" role="switch" aria-checked={checked} aria-label={label} disabled={disabled} onClick={() => onChange(!checked)}><span /></button>;
}

export function Dialog({ title, onClose, children, wide, footer, head }: { title: string; onClose: () => void; children: ComponentChildren; wide?: boolean; footer?: ComponentChildren; head?: ComponentChildren }) {
  useEffect(() => {
    const k = (e: KeyboardEvent) => { if (e.key === 'Escape') onClose(); };
    document.addEventListener('keydown', k); document.body.style.overflow = 'hidden';
    return () => { document.removeEventListener('keydown', k); document.body.style.overflow = ''; };
  }, []);
  return <div class="overlay" onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
    <div class={'dialog' + (wide ? ' dialog-wide' : '')} role="dialog" aria-modal="true" aria-label={title}>
      <div class="dialog-head">
        <h2 class="display" style={{ flex: 1, minWidth: 200, fontSize: 20, fontWeight: 600 }}>{title}</h2>
        {head}
        <button class="btn btn-ghost btn-icon" aria-label="Close" onClick={onClose} autoFocus><Icon name="x" /></button>
      </div>
      {children}
      {footer && <div class="dialog-foot">{footer}</div>}
    </div>
  </div>;
}

let toastSet: ((m: string | null) => void) | null = null;
export function toast(m: string) { toastSet?.(m); }
export function Toaster() {
  const [m, setM] = useState<string | null>(null);
  useEffect(() => { toastSet = setM; return () => { toastSet = null; }; }, []);
  useEffect(() => { if (!m) return; const t = setTimeout(() => setM(null), 2600); return () => clearTimeout(t); }, [m]);
  return m ? <div class="toast" role="status">{m}</div> : null;
}

/** CE's settings tile (components/generic.ex `tile`): title and subtitle, a divider, then the content. */
export function Card({ title, desc, action, children, danger }: { title: ComponentChildren; desc?: ComponentChildren; action?: ComponentChildren; children?: ComponentChildren; danger?: boolean }) {
  return <section class="shadow-sm bg-white dark:bg-gray-900 rounded-md">
    <header class="relative py-4 px-6 flex flex-wrap items-start gap-3">
      <div class="flex-1 min-w-[220px]">
        <h2 class={'text-lg font-medium leading-7 m-0 ' + (danger ? 'text-red-600 dark:text-red-500' : 'text-gray-900 dark:text-gray-100')}>{title}</h2>
        {desc && <div class="text-sm mt-px text-gray-500 dark:text-gray-400 leading-5">{desc}</div>}
      </div>
      {action}
    </header>
    {children != null && children !== false && <><div class="border-b border-gray-200 dark:border-gray-700 mx-6" /><div class="p-6 flex flex-col gap-4 text-gray-900 dark:text-gray-100">{children}</div></>}
  </section>;
}

/** CE's settings layouts (site_settings.html.heex / settings.html.heex): back link, title, sidebar, tiles. */
export function SettingsLayout({ initials, back, title, sections, current, href, children }: {
  initials?: string; back?: { href: string; label: string }; title: string; sections: [string, string][]; current: string; href: (k: string) => string; children: ComponentChildren;
}) {
  return <div class="flex flex-col min-h-screen bg-gray-50 dark:bg-gray-950">
    <TopBar initials={initials} />
    <main class="flex-1"><div class="container pt-6">
      {back && <Link class="text-indigo-600 dark:text-indigo-500 font-semibold text-sm" href={back.href}>← {back.label}</Link>}
      <div class="pb-5 border-b border-gray-200 dark:border-gray-750">
        <h2 class="text-2xl font-bold leading-7 text-gray-900 dark:text-gray-100 sm:text-3xl sm:leading-9 sm:truncate m-0 mt-2">{title}</h2>
      </div>
      <div class="lg:grid lg:grid-cols-12 lg:gap-x-5 lg:mt-4">
        <div class="lg:col-span-3">
          <select class="lg:hidden mt-4 block w-full h-10 pl-3 pr-10 text-sm rounded-md border border-gray-300 dark:border-gray-750 bg-white dark:bg-gray-750 text-gray-900 dark:text-gray-100" aria-label="Section" value={current}
            onChange={(e) => navigate(href((e.target as HTMLSelectElement).value))}>{sections.map(([k, l]) => <option key={k} value={k}>{l}</option>)}</select>
          <div class="hidden lg:block py-4 sticky top-0">
            <div class="flex flex-col gap-0.5 -ml-2">
              {sections.map(([k, l]) => <Link key={k} href={href(k)} aria-current={current === k ? 'page' : undefined}
                class={'text-sm flex items-center px-2 py-2 leading-5 font-medium rounded-md transition ease-in-out duration-150 hover:no-underline ' + (current === k
                  ? 'text-gray-900 dark:text-gray-100 bg-gray-150 font-semibold dark:bg-gray-850'
                  : 'text-gray-600 dark:text-gray-300 hover:text-gray-900 dark:hover:text-gray-100 hover:bg-gray-100 dark:hover:bg-gray-850')}>{l}</Link>)}
            </div>
          </div>
        </div>
        <div class="lg:col-span-9 lg:mt-4 mt-4 flex flex-col gap-6">{children}</div>
      </div>
    </div></main>
    <Footer />
  </div>;
}

export function Field({ label, hint, error, children }: { label: string; hint?: string; error?: string | null; children: ComponentChildren }) {
  return <label class="field">{label}{children}{error ? <span class="error">{error}</span> : hint && <span class="hint">{hint}</span>}</label>;
}

export function ErrorNote({ error, notFound }: { error?: Error | null; notFound?: string }) {
  if (!error) return null;
  if (notFound && (error as { status?: number }).status === 404) return <div class="notice">{notFound}</div>;
  return <div class="notice notice-error" role="alert">{error.message}</div>;
}
export function Skeleton({ h = 38, rows = 1 }: { h?: number; rows?: number }) {
  return <div style={{ display: 'flex', flexDirection: 'column', gap: 6 }}>{Array.from({ length: rows }, (_, i) => <div key={i} class="skeleton" style={{ height: h }} />)}</div>;
}
export const val = (e: Event) => (e.currentTarget as HTMLInputElement).value;

/** A button that asks before doing something destructive, in our own dialog. */
export function ConfirmButton({ label, title, body, confirmLabel, onConfirm, class: cls = 'btn btn-ghost btn-sm', danger = true, ariaLabel }: { label: ComponentChildren; title: string; body: ComponentChildren; confirmLabel: string; onConfirm: () => Promise<unknown> | void; class?: string; danger?: boolean; ariaLabel?: string }) {
  const [open, setOpen] = useState(false); const [busy, setBusy] = useState(false);
  return <>
    <button class={cls} aria-label={ariaLabel} style={danger && cls.includes('ghost') ? { color: 'var(--bad)' } : undefined} onClick={() => setOpen(true)}>{label}</button>
    {open && <Dialog title={title} onClose={() => setOpen(false)} footer={<><button class="btn" onClick={() => setOpen(false)}>Cancel</button>
      <button class={danger ? 'btn btn-danger' : 'btn btn-primary'} disabled={busy} onClick={async () => { setBusy(true); try { await onConfirm(); setOpen(false); } catch (e) { toast((e as Error).message); } finally { setBusy(false); } }}>{confirmLabel}</button></>}>
      <div class="dialog-body"><div>{body}</div></div></Dialog>}
  </>;
}
