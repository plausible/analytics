import type { Theme } from './api';
const mq = matchMedia('(prefers-color-scheme: dark)');
const urlTheme = new URLSearchParams(location.search).get('theme') as Theme | null;
export const themeForcedByUrl = urlTheme === 'light' || urlTheme === 'dark' || urlTheme === 'system';
if (urlTheme === 'light' || urlTheme === 'dark' || urlTheme === 'system') localStorage.setItem('pl-theme', urlTheme);
let current: Theme = (localStorage.getItem('pl-theme') as Theme) || 'system';
function apply() { document.documentElement.classList.toggle('dark', current === 'dark' || (current === 'system' && mq.matches)); }
mq.addEventListener('change', apply);
export function getTheme(): Theme { return current; }
export function isDark() { return document.documentElement.classList.contains('dark'); }
export function setTheme(t: Theme) { current = t; localStorage.setItem('pl-theme', t); apply(); }
apply();
