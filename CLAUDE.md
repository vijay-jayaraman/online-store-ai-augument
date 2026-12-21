# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project status

A single-seller PDF e-book store (MERN, INR, Razorpay) built as an npm workspaces monorepo. Development follows the issues in `docs/MILESTONES.md` in order. M0-01 (repository root tooling), M0-02 (`packages/shared`), M0-03 (`apps/api` skeleton), M0-04 (API tests), M0-05 (`apps/store` skeleton), M0-06 (`apps/admin` skeleton), M0-07 (frontend tests), and M0-08 (Playwright e2e) are done, so milestone M0 is complete (tagged `v0.1.0`). In M1 (CI pipeline), M1-01 (lint workflow), M1-02 (tests with coverage thresholds in CI), M1-03 (dependency audit and Dependabot), M1-04 (Playwright e2e in CI), and M1-05 (branch protection and templates) are done, so milestone M1 is complete (tagged `v0.2.0`). In M2 (Docker), M2-01 (API and worker image), M2-02 (web image), M2-03 (Compose files), and M2-04 (store and admin split into their own images; CI builds, smoke-tests, and pushes images to GHCR) are done, so milestone M2 is complete (tagged `v0.3.0`). In M3 (staging VPS and continuous deployment), M3-01 (provision and secure the staging VPS) is done.

The API reads `apps/api/.env` (copy `apps/api/.env.example`) and needs MongoDB and Redis running locally. Start them with `docker compose -f docker-compose.dev.yml up -d` (see Compose below). Health check: `GET http://localhost:4000/api/v1/health`.

The background worker is `apps/api/src/worker.js` (`npm run worker -w apps/api`, or `dev:worker` with `--watch`). For now it is a placeholder that connects to Redis and logs "Worker ready"; BullMQ queues come later, each with its own connection. It validates the same env as the API, so `MONGODB_URI` and `CORS_ORIGINS` must be set too. The root `npm run dev` does not start it.

**Docker image (API and worker, M2-01):**

- `apps/api/Dockerfile`, built from the repository root: `docker build -f apps/api/Dockerfile -t bookstore-api .`
  - Two stages on `node:24-alpine`:
    - `deps` runs `npm ci --omit=dev --workspace apps/api --ignore-scripts`. All workspace `package.json` files are copied because `npm ci` checks the lockfile against every workspace.
    - `runtime` copies only the production `node_modules`, `packages/shared/src` (`node_modules/@bookstore/shared` links to it), and `apps/api/src`.
  - It runs as the non-root `node` user with `NODE_ENV=production`, and no `.env` file is copied in. Pass config with `-e` or `--env-file`.
  - About 200 MB unpacked (67 MB compressed). Docker Desktop's `docker image ls` shows a higher "disk usage", because its containerd store keeps both.
- `HEALTHCHECK` calls `/api/v1/health` with Node's `fetch`, so the container is `healthy` only when MongoDB and Redis are reachable.
- API: `docker run -p 4000:4000 -e MONGODB_URI=mongodb://host.docker.internal:27017/bookstore -e REDIS_URL=redis://host.docker.internal:6379 -e CORS_ORIGINS=http://localhost:5173 bookstore-api`
- Worker (no HTTP server, so no health check): `docker run --no-healthcheck -e … bookstore-api node src/worker.js`
- `.dockerignore` (repository root) keeps `node_modules`, `.git`, real `.env` files, `Notes/`, `docs/`, `mock_ui/`, and test output out of the build context.

**SPA images (store and admin; M2-02, split per app in M2-04):**

- One image per app from `deploy/spa.Dockerfile`, selected with `APP`, built from the repository root:
  - `docker build -f deploy/spa.Dockerfile --build-arg APP=store -t bookstore-store .`
  - `docker build -f deploy/spa.Dockerfile --build-arg APP=admin -t bookstore-admin .`
  - Stage `build` (`node:24-alpine`) runs `npm ci --workspace apps/$APP` (dev dependencies included) and `npm run build -w apps/$APP`. Any other `APP` fails at `COPY apps/${APP}`.
  - Stage `runtime` (`caddy:2-alpine`) holds only Caddy and that app's `dist` in `/srv`; no Node, no code of the other app. About 25 MB compressed each.
  - `VITE_*` values are baked in at build time, so build one image per app and environment with `--build-arg`: `VITE_API_URL` (both; default `http://localhost:4000/api/v1`), `VITE_STORE_URL` (admin "View store" link; default `http://localhost:8080`), and `VITE_GOOGLE_CLIENT_ID`, `VITE_RAZORPAY_KEY_ID`, `VITE_CDN_URL` (empty; read from M5, M9, M7/M10). The `SecretsUsedInArgOrEnv` build check is skipped because these are all public.
  - `caddy validate` runs at build time, so a broken Caddyfile fails the build.
- `deploy/spa.Caddyfile`: one site on `:8080` inside every SPA container, plain HTTP, zstd/gzip. TLS and domain routing belong to the edge `proxy` service (`deploy/Caddyfile`, M4).
  - `/assets/*` (content-hashed): `Cache-Control: public, max-age=31536000, immutable` on existing files, and no SPA fallback, so a missing asset is a plain 404.
  - Everything else: `Cache-Control: no-cache`, and `try_files {path} /index.html` so deep links such as `/books/some-slug` load the app.
- Run: `docker run -d -p 8080:8080 bookstore-store` and `docker run -d -p 8081:8080 bookstore-admin`. The `HEALTHCHECK` fetches `/`. The API's `CORS_ORIGINS` must include `http://localhost:8080,http://localhost:8081`.
- Playwright against the images (API running on 4000): `STORE_URL=http://localhost:8080 ADMIN_URL=http://localhost:8081 npm run test:e2e -w e2e -- --project=chromium`.

**Compose (M2-03):**

- `docker-compose.dev.yml` (project `bookstore-dev`): MongoDB 8 on 27017 and Redis 8 on 6379, with health checks and named volumes, for `npm run dev` and local e2e runs. `down -v` deletes the data.
- `deploy/compose.local.yml` (project `bookstore-local`): `store`, `admin`, `api`, `worker`, `mongo`, `redis`, built from `apps/api/Dockerfile` and `deploy/spa.Dockerfile` with `up --build`. CI's `docker` job uses it for the smoke test.
  - Publishes only 8080 (store), 8081 (admin), and 4000 (API); MongoDB and Redis stay on the Compose network (`mongodb://mongo:27017/bookstore`, `redis://redis:6379`), so it can run next to the dev databases but not next to `npm run dev` (port 4000).
  - `api` and `worker` share the image `bookstore-api:local` and the env block (`x-api-env`, `CORS_ORIGINS` 8080/8081), and wait for `mongo` and `redis` with `condition: service_healthy`. `store` (host 8080) and `admin` (host 8081 → container 8080) wait for a healthy `api`; rebuild or restart one alone with `docker compose -f deploy/compose.local.yml up -d --build admin`.
  - The worker has `healthcheck: disable: true`, because the image's HTTP health check does not apply to it.
  - The store home page shows "API is up" when the stack is connected.

**Staging VPS (M3-01):**

- Ubuntu 24.04 LTS, set up with `deploy/vps/setup-staging-vps.sh` (runbook: `deploy/vps/README.md`). It runs as root and is safe to re-run, in two phases:
  - `setup <public key>`: UTC, updates, a `deploy` user (`sudo` group; its password is only for `sudo`) with the SSH key, `ufw` (incoming allowed only on the SSH port, 80, 443), a `fail2ban` `sshd` jail, unattended security upgrades, and a 2 GB swap file.
  - The SSH port is detected from `sshd -T` (override or add one with `SSH_PORT=<port>`); a stale 22 rule is removed when sshd is not on 22. The staging VPS is a NAT VPS: SSH is reached on a provider-forwarded public port (`ssh -p <port>`, `scp -P <port>`), and connecting to its own public IP from inside the server is refused.
  - `lockdown`: `/etc/ssh/sshd_config.d/00-hardening.conf` with key-only login as `deploy` (`PermitRootLogin no`, `PasswordAuthentication no`, `AllowUsers deploy` plus any `EXTRA_SSH_USERS`). It wins over cloud-init's `50-cloud-init.conf` because sshd keeps the first value. It refuses while `ufw` would block the SSH port and lists the other users who lose SSH access. Run it only after `ssh -p <port> deploy@<server>` works.
  - `check`: read-only report for verification.
- Check the script with ShellCheck: `docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable deploy/vps/setup-staging-vps.sh`.
- **Docker bypasses `ufw` for published ports**, so staging Compose files publish only 80/443 (the `proxy` service, M4); everything else stays on the Compose network.
- Never commit the server IP address, SSH keys, or passwords. GitHub Actions gets its own deploy key in M3-04.

The store app (`npm run dev -w apps/store`, http://localhost:5173) calls the API at `VITE_API_URL` (default `http://localhost:4000/api/v1`; override in `apps/store/.env`).

- **App shell:** `src/app/` holds `makeStore()`, the `routes` array (shared by the browser router and future memory-router tests), and the listener middleware.
- **API calls:** RTK Query endpoints are added to `src/api/baseApi.js` with `injectEndpoints`.
- **Themes:** daisyUI themes `light` and `dark` are defined in `src/styles/index.css` from the `mock_ui` tokens. The theme lives in `features/ui/uiSlice.js`; a listener applies `data-theme` and saves it to `localStorage` (`bookstore.theme`). An inline script in `index.html` applies the saved theme before render.

The admin app (`npm run dev -w apps/admin`, http://localhost:5174) has the same foundation, copied from the store, not shared: `packages/shared` holds only Zod schemas and constants. It also uses `VITE_STORE_URL` for the "View store" link.

- **Navigation:** `src/app/nav.js` (`NAV_GROUPS`) is the single list of admin sections. The sidebar and the routes in `src/app/routes.jsx` are both built from it, so add a section there. `/` redirects to `/books`.
- **Layout:** `AdminLayout` uses the daisyUI `drawer`, always open from `lg`; below that the menu button opens it. The sidebar comes before the content in the DOM for keyboard order. Sidebar colours are the `--sidebar-*` variables in `src/styles/index.css`.

**Read first:**

- `docs/SRS.md`: the requirements (IDs like `PAY-08`, `SEC-07`), the pinned package versions (§7), and the target folder structure (§7.4).
- `docs/MILESTONES.md`: each issue's tasks, acceptance criteria, and test criteria.
- `docs/ISSUES.md`: the same issues as a table with labels and dependencies. These are GitHub issues #1–#79, numbered in M0-01 to M15-06 order.

## Commands

Run from the repository root. Node 24 (`.nvmrc`), npm 11.

```bash
npm ci                     # install all workspaces
npm run dev                # start every workspace with a "dev" script, in parallel
npm run lint               # ESLint 10 on the whole repo (lint:fix to fix)
npm run format:check       # Prettier check (format to write)
npm test                   # "test" in every workspace that defines it
npm run test:coverage
npm run test:e2e           # "test:e2e" in every workspace that defines it

npm run dev -w apps/api    # one workspace
npm test -w apps/api -- tests/unit/pricing.test.js -t "applies tax"   # one test file or test name (Vitest)
npm run test:unit -w apps/api          # one Vitest project (also test:integration)
npm run install:browsers -w e2e        # one-time Playwright browser download (Chromium, Firefox, WebKit)
npm run test:e2e -w e2e -- --project=chromium tests/smoke.spec.js   # one Playwright project or spec
```

`dev`, `test`, `test:coverage`, and `test:e2e` go through `scripts/run-workspaces.js`:

- It runs the script only in workspaces that define a script with that exact name.
- It exits 0 when no workspace defines it.
- So a new workspace must define `dev` / `test` / `test:coverage` (and `e2e` must define `test:e2e`), or the root script silently skips it.
- It exists because `npm run --workspaces --if-present` fails with "No workspaces found!" when there are none, and because npm runs workspace scripts one at a time.

## CI

- GitHub Actions workflow `.github/workflows/ci.yml` (`CI`) runs on every pull request, on pushes to `main` and `v*.*.*` tags, and weekly on `main` (Monday 03:00 UTC, to catch newly published advisories).
- Job `lint`: `npm ci`, `npm run lint`, `npm run format:check` on Ubuntu with Node from `.nvmrc`. Reproduce locally with the same three commands.
- Job `test`: runs `npm run test:coverage` once per workspace (shared, api, store, admin), each as its own step that runs even if an earlier one failed. It then writes a coverage table to the job summary (`scripts/coverage-summary.js`) and uploads the HTML reports as the `coverage` artifact (14 days; `gh run download <run-id> -n coverage`).
- Coverage thresholds (lines) live in each workspace's `vitest.config.js`: 80% for `apps/api` and `packages/shared`, 70% for `apps/store` and `apps/admin`. They also apply to local `test:coverage`. Never lower them to get green; add tests. Keep `WORKSPACES` in `scripts/coverage-summary.js` in sync.
- Entry points are excluded from coverage (`apps/api/src/server.js`, `apps/api/src/worker.js`, the apps' `src/main.jsx`).
- Job `audit`: `npm audit --audit-level=high` (SEC-11). It reads only `package-lock.json`, so it skips `npm ci`. High and critical advisories fail it; lower ones are only listed. Reproduce locally with the same command; fix with `npm audit fix` (lockfile) in its own `fix:` PR.
- Dependabot (`.github/dependabot.yml`) opens update PRs every Monday:
  - `npm` (the root lockfile covers all workspaces): minor and patch updates grouped into one PR, each major as its own PR. `ignore` rules skip jsdom 30+ (needs Node ≥ 24.15) and majors of packages pinned in SRS §7 (`ioredis`, `react-router`, `@testing-library/jest-dom`); update the SRS before removing one;
  - `github-actions`: all grouped;
  - `docker`: `/apps/api` (the `node` base image of `apps/api/Dockerfile`) and `/deploy` (the `node` and `caddy` base images of `deploy/spa.Dockerfile`).
  - Its PRs are titled `chore(deps): …` (not issue IDs) and run the full CI. Dependabot alerts and security updates are enabled in the repo settings.
  - If a group PR fails with "Cannot find package 'vitest'" (a copy nested in each workspace instead of the root), run `npm dedupe` on its branch and push the lockfile.
- Job `e2e` (`needs: [lint, test]`, SRS §8.4): runs `npm run test:e2e` with MongoDB 8 and Redis 8 as service containers. Playwright browsers are cached by Playwright version (`~/.cache/ms-playwright`); on a hit only `playwright install-deps` runs. On failure it uploads the `playwright-report` artifact (HTML report and `test-results/` traces, 14 days); open a trace with `npx playwright show-trace <trace.zip>`. It tests the dev servers; testing the production build comes with the Docker images (M2).
- Job `docker` (M2-04; runs in parallel with the others):
  - Builds `bookstore-api`, `bookstore-store`, and `bookstore-admin` with Buildx (`load: true`, tagged `:local`), with layers cached in the GitHub Actions cache (`type=gha`, one scope per image).
  - Smoke test: `docker compose -f deploy/compose.local.yml up -d --no-build --wait`, then `curl -f` on `/api/v1/health`, the store (8080), and the admin (8081). On failure it prints `docker compose ps -a` and the logs. Reproduce locally with `docker compose -f deploy/compose.local.yml up --build --wait` and the same `curl` calls.
  - Pushes to GHCR only on `push` events (never on PRs or the schedule), logged in with `GITHUB_TOKEN` (`packages: write` on this job only):

    | Event          | `bookstore-api`      | `bookstore-store`, `bookstore-admin` |
    | -------------- | -------------------- | ------------------------------------ |
    | push to `main` | `:<sha>`, `:staging` | `:staging-<sha>`, `:staging`         |
    | tag `v1.2.3`   | `:1.2.3`             | `:production-1.2.3`                  |

  - The API image is the smoke-tested one, retagged. The SPA images are rebuilt with the environment's build args from repository variables (`STAGING_VITE_*` on `main`, `PRODUCTION_VITE_*` on tags: `API_URL`, `STORE_URL`, `GOOGLE_CLIENT_ID`, `RAZORPAY_KEY_ID`, `CDN_URL`). Unset URLs fall back to the local defaults until M3 and M15 set them.
- Keep job names stable: the `main` ruleset (see Workflow) requires `lint`, `test`, `audit`, `e2e`, and `docker` by name. Renaming or adding a required job means updating `.github/rulesets/main.json` too.
- A newer push to a PR cancels its older run; runs on `main` always finish. The workflow token is read-only (`contents: read`).
- MongoDB binary: `lint` sets `MONGOMS_DISABLE_POSTINSTALL=1` (no download). `test` sets `MONGOMS_DOWNLOAD_DIR=$HOME/.cache/mongodb-binaries` (outside `node_modules`, which `npm ci` wipes) and caches it with `actions/cache`, keyed by the version pinned in `apps/api/package.json`.

## Lint and format

- Flat config in `eslint.config.js`:
  - `apps/store` and `apps/admin`: `react-hooks`, `react-refresh`, browser globals.
  - API, `packages/`, `e2e/`, `scripts/` and root config files: `eslint-plugin-n`, Node globals.
  - `eslint-config-prettier` stays last.
- Do not add `eslint-plugin-react` or `eslint-plugin-jsx-a11y`. Their releases do not support ESLint 10 and break `npm ci` with a peer dependency conflict.
- `docs/` and `mock_ui/` are reference material; `docs/`, `mock_ui/`, and `Notes/` are excluded from both ESLint and Prettier.
- Prettier: single quotes, semicolons, trailing commas, print width 100. Line endings are LF (`.gitattributes`).
- Everything is ES modules (`"type": "module"`). The codebase is JavaScript (`.js`/`.jsx`), not TypeScript.

## Architecture (target, from SRS §1–§7)

- **Apps and ports:**
  - `apps/store` (buyer SPA): 5173
  - `apps/admin` (seller SPA): 5174
  - `apps/api` (Express 5 REST API): 4000, routes under `/api/v1`
  - Both SPAs use React 19 + Vite 8, Redux Toolkit/RTK Query and Tailwind 4 + daisyUI 5. They are static builds served by Caddy, which also reverse-proxies the API.
- **Shared validation:**
  - Zod schemas and constants live only in `packages/shared` (`@bookstore/shared`).
  - The API and both frontends import them from there; never redefine a schema inside an app.
  - Every request body, query, and param is validated.
  - API errors always use `{ error: { code, message, details } }`.
- **API layout:**
  - `src/modules/<group>/` with `*.routes.js`, `*.controller.js`, `*.service.js`.
  - Mongoose models in `src/models/` (one per collection, SRS §6).
  - `app.js` is separate from `server.js`, so Supertest can test the app without opening a port.
  - `worker.js` is a separate entry point for BullMQ jobs (emails, invoices, webhook side effects, expiring pending orders).
  - The API and worker are the same Docker image run with different commands.
- **Frontend state:**
  - Server data lives only in RTK Query with cache tags.
  - Client state (auth user and access token, guest cart, UI flags) lives in Redux slices.
  - The guest cart is persisted to localStorage via `createListenerMiddleware`.
  - A shared base query refreshes the token on 401 and retries once.
  - Zustand and TanStack libraries are out of scope.
- **Auth:**
  - Google One Tap with a button fallback. The API verifies the Google ID token server-side.
  - The access token lasts about 15 minutes. The refresh token is an httpOnly cookie, rotated on every refresh and revoked on logout.
  - The admin is identified by an email allowlist, and the `admin` role is checked on every admin route.
  - End-to-end tests sign in through `POST /auth/test-login`, which exists only when `NODE_ENV === "test"`.
- **Payments (Razorpay):**
  - Prices and tax always come from the database, never from the client.
  - The verified `payment.captured` webhook is the only thing that marks an order `paid` and creates entitlements. Its signature is checked against the **raw** body.
  - Webhook processing must be idempotent.
- **Files (Cloudflare R2):**
  - The admin uploads directly to R2 through signed upload URLs.
  - Full PDFs are never public. Downloads use 5-minute signed URLs, issued only after an entitlement check, with download limits and logging.
- **Cross-cutting:**
  - Redis-backed rate limits on auth, checkout, download, and upload-signing routes.
  - From M6 onward, every admin create, update, delete, refund, or block action writes an audit log entry.

## Testing

- Vitest everywhere; Supertest + `mongodb-memory-server` for API integration tests.
- API tests (`apps/api/vitest.config.js`) have two projects:
  - `unit` (`tests/unit/`).
  - `integration` (`tests/integration/`). One in-memory MongoDB is started in global setup. Each worker uses its own database, and collections are cleared after every test.
  - The API tests need no running services. The MongoDB 8 binary version is pinned in `apps/api/package.json` and downloaded once to `node_modules/.cache`.
  - Redis is not started in tests; mock `src/config/redis.js` with `vi.mock` where a test needs it.
  - Connection code is unit-tested against fakes: `tests/unit/redis.test.js` mocks `ioredis` with an `EventEmitter`-based client; `tests/unit/db.test.js` mocks `mongoose` and `node:timers/promises` so retry backoff runs instantly. Both mock `src/config/logger.js` with spies (`vi.hoisted`).
  - Build the app with `api()` from `tests/helpers/app.js` (Supertest; no port opened).
  - Test env values are set in `test.env` of the Vitest config, with `LOG_LEVEL=silent`.
- Testing Library + jsdom + MSW for component tests; Playwright in `e2e/` with `STORE_URL`, `ADMIN_URL`, and `API_URL`.
- Store and admin component tests (`apps/{store,admin}/vitest.config.js`, which merges `vite.config.js`) share the same layout:
  - `tests/setup.js` loads `@testing-library/jest-dom/vitest` and starts the MSW server with `onUnhandledFrame: 'error'` (MSW 3; v2 called it `onUnhandledRequest`), so any request without a handler fails. After each test it runs `cleanup()`, resets handlers, clears `localStorage`, and removes `data-theme`. It also stubs `window.scrollTo` for `<ScrollRestoration>`.
  - `tests/mocks/handlers.js` holds the default happy-path handlers, built with `apiUrl(path)` from `API_URL`. Add one per new endpoint, and override per test with `server.use(...)` (`http`/`HttpResponse` come from `msw/http`).
  - `tests/utils/renderWithProviders.jsx`: `renderWithProviders(ui, { route, preloadedState })` renders one component; `renderApp(route)` renders the real `routes`. Both use a fresh `makeStore()` and a memory router, and return `{ store, router, user, ... }`.
  - Vitest globals are off: import `describe`/`it`/`expect` from `vitest`.
  - `jsdom` is on 29.x because 30.x needs Node ≥ 24.15.
- Playwright e2e tests (`e2e/playwright.config.js`, specs in `e2e/tests/`):
  - Projects: `chromium`, `firefox`, `webkit`, and `mobile` (Pixel 7). Every spec runs in all four.
  - URLs come from `e2e/support/urls.js` (`STORE_URL`, `ADMIN_URL`, `API_URL`, default localhost; optional `e2e/.env` via `process.loadEnvFile`, hence `engines.node >=24.10`). Specs use these absolute URLs, not a `baseURL`.
  - `webServer` starts the store and admin dev servers and the API (`npm run start -w apps/api`) only for localhost URLs, reusing running ones outside CI. With staging URLs nothing starts locally.
  - The API gets an explicit env (it ignores `apps/api/.env` for those keys): `NODE_ENV=test`, database `bookstore-e2e`, `LOG_LEVEL=warn`. Override the stores with `E2E_MONGODB_URI` / `E2E_REDIS_URL`. It is ready only when `/api/v1/health` returns 200, so **local e2e runs need MongoDB and Redis running** (`docker compose -f docker-compose.dev.yml up -d`); otherwise Playwright times out after 60 s, and the API's log lines above the error show why.
  - `tests/api-health.spec.js` checks the health endpoint with the `request` fixture (no page).
  - On mobile the admin sidebar is a drawer: click "Open navigation" before asserting on it.
  - `e2e` defines `test:e2e`, not `test`, so the root `npm test` never launches browsers.
- Each issue's **Test criteria** in MILESTONES.md lists the tests that must exist before it is closed.
- Required test cases are TC-01 to TC-10 in SRS §8.3.

## Workflow

- One issue per branch and pull request.
  - Branch names: `feat/M5-02-google-sign-in`, `fix/...`, `chore/...`.
  - The pull request title starts with the issue ID, e.g. `M0-01 · ...`.
  - Squash merge into `main` (the only merge method enabled); merged branches are deleted automatically.
  - Create the branch with `gh issue develop <n> --name <branch> --checkout` so it is linked to the issue.
  - New issues and PRs start from `.github/ISSUE_TEMPLATE/feature.md` and `.github/pull_request_template.md` (the Definition of Done checklist).
- `main` is protected by the repository ruleset in `.github/rulesets/main.json` (M1-05):
  - A pull request is required (0 approvals: the only collaborator can't approve their own PR, so "reviewed" means the author's own review).
  - `lint`, `test`, `audit`, `e2e`, and `docker` must pass, reported by GitHub Actions (`integration_id` 15368), on a branch that is up to date with `main`.
  - No force-push or deletion of `main`, and no bypass, admins included. If CI itself is broken, the only way round is editing the ruleset.
  - When a PR falls behind `main`, run `gh pr update-branch <n>`. `gh pr merge <n> --squash --auto` merges once the checks pass.
  - A skipped `e2e` (because `lint` or `test` failed) counts as passing, but the failed check still blocks the merge.
  - The file is the source of truth. After editing it, apply it with `gh api -X PUT repos/vijay-jayaraman/online-store-ai-augument/rulesets/<id> --input .github/rulesets/main.json` (list ids with `gh api repos/vijay-jayaraman/online-store-ai-augument/rulesets`).
- Commits follow Conventional Commits (`feat:`, `fix:`, `test:`, `chore:`, `docs:`).
- If an issue's scope changes, edit `docs/MILESTONES.md` first, then `docs/ISSUES.md` and the GitHub issue body.
- When a milestone is complete, tag `main` as `v0.<milestone+1>.0`.
- New environment variables go in `.env.example` (root and per app). Real `.env` files are git-ignored.
- `mock_ui/` is a static HTML/CSS/JS UI mockup ("Page & Pine") to use as the visual reference for the store and admin apps.
- Do not read, search, or edit any file in `Notes/`. It holds the user's personal notes, not project material. Exclude it from Grep/Glob searches as well.
- The development machine is Windows, with PowerShell as the default shell.
