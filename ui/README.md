# plausible-rs UI

The dashboard, settings, sites list, account and sign-in screens for plausible-rs.
Preact + Vite + TypeScript. About 36 KB of gzipped JavaScript and 4 KB of CSS, plus self-hosted Inter (only the subsets a page uses are downloaded).

## Build

```sh
npm ci
npm run build      # type-checks, then writes dist/
```

`dist/` is not committed. The `plausible-rs` binary embeds it and serves it at `/` with an SPA fallback, so every non-`/api` path returns `index.html`.

## Develop

```sh
npm run dev:mock   # the whole UI against an in-browser fake API (sign in with password1234, 2FA code 123456)
npm run dev        # against a running plausible-rs, proxied from PLAUSIBLE_API (default http://localhost:8000)
```

`?theme=light|dark` on any URL forces a theme, which helps with screenshots.

## Layout

- `src/styles.css`: the design tokens ("Quiet instrument") for light and dark, and the shared component classes.
- `src/lib/api.ts`: every API call and its types. `API.md` lists the endpoints.
- `src/lib/query.ts`: date ranges, intervals and filters, kept in the URL so dashboards can be shared.
- `src/pages/`: Dashboard (with Conversions), Sites, Account, Auth, and `settings/` for site settings.
- `src/lib/mock.ts`: the dev-only fake API. It is never part of a production build.

## Routes

These match Plausible CE's URLs: `/login`, `/register`, `/activate`, `/password/request-reset`, `/password/reset?token=`, `/sites`, `/sites/new`, `/settings/:section`, `/:domain`, `/:domain/settings/:section` and `/share/:domain?auth=`.
