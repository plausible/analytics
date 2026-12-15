import { render } from 'preact';
import './tw.css';
import './lib/theme';
import { App } from './app';

async function boot() {
  // `npm run dev:mock` serves the whole UI from an in-browser fake API. Never in production builds.
  if (import.meta.env.DEV && import.meta.env.VITE_MOCK) await import('./lib/mock').then((m) => m.installMock());
  render(<App />, document.getElementById('app')!);
}
boot();
