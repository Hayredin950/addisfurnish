# AddisHome — Production Deployment Runbook

This guide takes the AddisHome marketplace from local development to a live product
for the public and testers. The repo is split into three parts:

| Folder | What it is | Deploys to |
|---|---|---|
| `web/` | Vite + React + TanStack Start (SSR) web app | Vercel / Cloudflare Pages / Netlify |
| `mobile/` | Expo SDK 57 (React Native) app | Google Play + Apple App Store (via EAS) |
| `supabase/` | Database migrations, RLS, storage buckets, edge functions | Supabase Cloud |

---

## Current state (verified)

| Area | Status |
|---|---|
| Database | 🔴 **Gone** — project ref `ctgulhtaefzsdfemggty` no longer resolves (NXDOMAIN). See the incident section below. |
| Edge functions | ⚠️ Deployed to the deleted project; must be redeployed after the database is restored |
| Web app | ⚠️ Live at `addisfurnish.vercel.app` but every query fails — the build has the dead Supabase URL baked in |
| Mobile app | ⚠️ Same dead backend; needs a new build after recovery |
| GitHub | ✅ `github.com/Hayredin950/addisfurnish`; `.env` correctly untracked |
| SMS OTP | ⚠️ Dev mode (code shown in console) — needs a real SMS provider |
| Supabase CLI | ✅ Installed (`supabase --version` → 2.115.0) |

---

# Incident 2026-12-07 — production backend disappeared

## What broke

The Supabase project `ctgulhtaefzsdfemggty` stopped existing. Confirmed from
public DNS, not from a guess:

```bash
$ dig +short ctgulhtaefzsdfemggty.supabase.co        # nothing
$ curl -sv https://ctgulhtaefzsdfemggty.supabase.co  # Could not resolve host
$ curl 'https://dns.google/resolve?name=ctgulhtaefzsdfemggty.supabase.co&type=A'
  {"Status":3,...}                                    # 3 = NXDOMAIN
```

A control query for another Supabase project returns Cloudflare A records, so
this was not a network or resolver problem on the machine doing the check. The
project's hostname is gone from `supabase.co` DNS entirely.

The web app was meanwhile happily serving HTTP 200 — the home page renders
from static markup, so the outage was invisible to uptime checks that only look
at status codes. That is why `web/src/routes/api.health.ts` now exists.

Last activity on the project was the deploy of `ccb16e5` on 2026-08-31, ~98 days
before the breakage. Free-plan Supabase projects are paused after **7 days with
low database activity**; paused projects are restorable for 1 year with data
intact, and a project the owner deletes is gone permanently. Both roads lead to
the same dashboard step below.

## Step 1 — check for a paused project (do this first, 1 minute)

<https://supabase.com/dashboard/organizations> → organisation
`rxkkfyrgzuwlxljenaiv` → look for the AddisFurnish project.

* **It is listed as paused** → press **Resume project**. Data, users and
  storage come back exactly as they were. Nothing else in this document is
  needed; then run `deploy` again only to refresh the keep-alive cron.
* **It is not listed at all** → the project was deleted. Data is unrecoverable
  through the platform; skip to Step 2 and rebuild from migrations.

Existing Supabase support can sometimes restore recently deleted projects —
worth one message before rebuilding: <https://supabase.com/dashboard/support/new>.

## Step 2 — rebuild on a fresh project

The 40 migrations in `supabase/migrations/` are the source of truth and have
been verified to apply cleanly to an empty database (see "Verified rebuild"
below). Create a project at <https://supabase.com/dashboard/new>, then:

```bash
SUPABASE_ACCESS_TOKEN=sbp_xxx \
PROJECT_REF=<new-ref> \
DB_PASSWORD='<db password>' \
VERCEL_TOKEN=vcp_xxx \
./supabase/scripts/rebuild-project.sh
```

The script applies migrations, sets edge-function secrets, deploys every
function, fixes auth redirect URLs, rewrites the ref/keys in `web/.env`,
`web/.env.local`, `mobile/eas.json` and `supabase/config.toml`, and updates the
Vercel env vars. Push to `main` afterwards so Vercel rebuilds with the new keys.

Afterwards, re-add the keep-alive watchdog and backups (both below), then
rebuild the mobile app — old APKs still contain the dead URL.

## Why not switch to Neon

Neon is Postgres only. This app uses Supabase for four things, and three of
them are not Postgres:

| Used for | Where it shows up |
|---|---|
| Postgres + RLS | 37 tables, 71 policies, 42 functions — portable |
| GoTrue auth | `supabase.auth.*` in 8 places across web + mobile: signup, password reset, OAuth, OTP, session refresh |
| Storage | `listing-images` and `verification-docs` buckets, signed URLs, upload/delete paths |
| Deno edge functions | `send-mail`, `send-push`, `telegram-bot`, `telegram-notify`, `cloudinary-sign`, `cloudinary-delete` |

Moving to Neon means rewriting authentication and storage, replacing RLS with
application-level checks (a security regression if rushed), and rewriting all
six edge functions — weeks of work, not a fix for a one-day outage. Neon's free
tier also scales compute to zero, but it never deletes data, which is the one
property worth having. The cheaper way to get that property here: keep Supabase
and add the guardrails below.

## The real fix — so it cannot happen silently again

1. **Keep-alive (in place).** `web/vercel.json` schedules
   `GET /api/health` daily. One authenticated database request a day is what
   Supabase's own docs say keeps a free project out of the pause window. It is
   deployed with the app, so it cannot be forgotten.
2. **Watchdog (in place).** `.github/workflows/health-check.yml` probes the
   same endpoint every 6 hours; a failed job emails the repo owner. This is the
   alarm that was missing — the site "looked fine" for months.
3. **Backups (needs one secret).** `.github/workflows/backup-db.yml` dumps the
   database weekly to a 90-day artifact. Add repo secret `SUPABASE_DB_URL`
   (Project Settings → Database → Session pooler URI) and trigger it once by
   hand from the Actions tab to confirm it works.
4. **Upgrade when the marketplace has real users.** Supabase Pro ($25/mo)
   cannot be paused and includes daily backups + PITR. Free tier has neither.
   Until then, items 1–3 are what stand between a pause and a dead product.
5. **`/api/health` is the uptime target.** Point any external monitor at
   `https://addisfurnish.vercel.app/api/health` and alert on `ok: false` or a
   non-200 status. It reports `dns`, `auth`, `rest` and `storage` separately, so
   the alert says which piece died.

## Verified rebuild

Applying every migration to an empty local stack (`supabase start`) was run to
prove the rebuild path before trusting it:

```
public tables: 37     categories seeded: 160
buckets: listing-images verification-docs
public functions: 42  RLS policies: 71   triggers: 22
```

It did not pass on the first try. `20260818130000_admin_promotion_code_flow.sql`
replaced `admin_confirm_role_change(_token text)` with a `_code` parameter, and
Postgres refuses to rename an input parameter in `CREATE OR REPLACE FUNCTION`
(SQLSTATE 42P13), so the chain died at migration 30 of 40. The file now drops
the old signature first. Any environment that already recorded that migration
never re-runs it, which is why the bug stayed hidden until a from-scratch
rebuild was attempted.

---

## Phase 0 — Repo hygiene (do this first, ~15 min)

1. Commit whatever is pending and push:

```bash
cd /home/hayredin/Documents/pro/addisfurnish
git add -A && git commit -m "Deployment prep" && git push origin main
```

2. **Security — verify `.env` is not tracked** (already done, but confirm):

```bash
git check-ignore web/.env mobile/.env && echo "ignored ✓"
```

3. Rotate the Supabase publishable/anon key once before the repo is shared with
   anyone: **Supabase → Project Settings → API keys → Roll**. The new key goes
   into `web/.env` and `mobile/.env` (both gitignored). Old key leaks (screenshots,
   CI logs) are the only real risk — the anon key is public by design, but rotation
   is cheap insurance.

4. Add a `LICENSE` and a privacy policy (stores require one). You can write the
   privacy policy by hand or use a generator; the app collects: name, phone,
   location (listings), and device push tokens.

---

## Phase 1 — Backend live (Supabase)

### 1.1 Install & link the CLI

```bash
npm i -g supabase            # or: brew install supabase/tap/supabase
supabase login               # opens browser; use the account that owns the project
cd /home/hayredin/Documents/pro/addisfurnish
supabase link --project-ref ctgulhtaefzsdfemggty
```

### 1.2 Apply all migrations

```bash
supabase db push             # applies every migration in supabase/migrations/
```

This creates/updates all tables (listings, messages, notifications, favorites,
`push_tokens`, seller verification, etc.), RLS policies, the realtime
publication, and the `push_on_notification` trigger that calls the edge function.

### 1.3 Deploy edge functions + secrets

```bash
supabase secrets set --env-file supabase/functions/.env
supabase functions deploy send-push        # push notifications
supabase functions deploy telegram-bot     # bot webhook: account linking, /stop, /help
supabase functions deploy telegram-notify  # channel posts + all Telegram alerts
```

Secrets are read from `supabase/functions/.env` — copy the template at
`supabase/functions/.env.example` and fill in real values first. All three
functions need `SUPABASE_URL` + `SUPABASE_SERVICE_ROLE_KEY`; `send-push`
optionally takes `EXPO_ACCESS_TOKEN`. Telegram setup (creating the bot and the
channel, registering the webhook) is documented in
[`supabase/functions/README.md`](supabase/functions/README.md).

> Note: `send-push` currently sends to Expo's public push API without a token
> (fine for MVP). Add `EXPO_ACCESS_TOKEN` from https://expo.dev/settings/access-tokens
> when you want strict project scoping.

### 1.4 Authentication configuration (Supabase dashboard → Authentication)

These are **mandatory** for real users:

1. **SMS provider (OTP login):** Supabase ships Twilio integration. For Ethiopian
   gateways (Afromessage, GeezSMS, Ethio Telecom), use the **Custom SMS provider
   webhook / Auth Hook** — Supabase calls your webhook with the OTP, you forward
   it to the gateway. Until this is set, OTP codes print to the console (dev mode).
2. **Email provider:** Supabase's built-in mail only delivers to whitelisted
   addresses. Connect **Resend** or SMTP under **Authentication → SMTP** so
   password-reset/welcome emails actually arrive.
3. **Google OAuth:** add Client ID/Secret if you want "Continue with Google".
4. **Redirect URLs:** add your production domain(s) to the allowlist. The mobile
   app uses the `addisfurnish://` deep-link scheme — add `addisfurnish://` too.
5. **Rate limits:** keep the built-in OTP rate limits (default is fine).

### 1.5 Project settings

- **Backups:** Free tier has **no backups** and pauses after 1 week of inactivity.
  Upgrade to **Pro ($25/mo)** for PITR backups + no pause.
- **Custom domain:** Optional; the default `*.supabase.co` URL works fine.

---

## Phase 2 — Web app deploy (Vercel recommended)

The web app is TanStack Start + Nitro (SSR). Pick the deploy target at build
time with `NITRO_PRESET`:

| Target | Build command | Output |
|---|---|---|
| Vercel | `NITRO_PRESET=vercel npm run build` | `.vercel/output` (auto-detected) |
| Cloudflare Pages | `NITRO_PRESET=cloudflare-module npm run build` | `.output` |
| Node server | `npm run build` | `.output` (run `node .output/server/index.mjs`) |

**Option A — Vercel (recommended):**

The Nitro Vercel build already emits a proper SSR output (`.vercel/output/`
with a `functions/__server.func` serverless function), so Vercel detects
everything automatically. Do **not** add a `vercel.json` SPA rewrite — it would
bypass the SSR function and break routes/auth.

1. Push the repo to GitHub (already at `github.com/Hayredin950/addisfurnish`).
2. Vercel dashboard → **Add New… → Project** → import `Hayredin950/addisfurnish`.
3. **Root directory:** `web`
4. **Install command:** `npm ci` (a `package-lock.json` is committed)
5. **Build command:** `NITRO_PRESET=vercel npm run build`
6. **Output directory:** leave empty — Nitro writes `.vercel/output` and Vercel
   picks it up automatically.
7. **Environment variables** (Project → Settings → Environment Variables):
   `VITE_SUPABASE_URL`, `VITE_SUPABASE_PUBLISHABLE_KEY`, and optionally
   `VITE_SITE_URL` (your production domain, e.g. `https://addisfurnish.vercel.app` — used
   for the og:image URL in social shares).
8. Deploy, then attach your custom domain under **Settings → Domains**.

**Option B — Cloudflare Pages:** root `web/`, build
`NITRO_PRESET=cloudflare-module npm run build`, output directory `.output`,
same env vars.

**Option C — Node hosting (Railway / Render / Fly):** root `web/`, build
`npm run build`, start command `node .output/server/index.mjs`.

---

## Phase 3 — Mobile app (EAS builds → stores)

### 3.1 One-time Expo setup

```bash
cd mobile
npm install
npx eas-cli@latest login            # expo.dev account
npx eas-cli@latest init             # creates eas.json + adds extra.eas.projectId to app.json
npx eas-cli@latest build:configure
```

`eas init` is what makes production push tokens work — the `projectId` is
required by `getExpoPushTokenAsync()`.

### 3.2 Build the app

```bash
npx eas build --profile development --platform android   # dev client (Expo Go for quick tests)
npx eas build --profile preview --platform android       # APK for testers (internal distribution)
npx eas build --profile production --platform android    # AAB for Play Store
npx eas build --profile production --platform ios        # needs Apple Developer $99/yr
```

`mobile/eas.json` already contains `development` / `preview` / `production`
profiles — edit as needed.

### 3.3 Distribution to testers (before store approval)

- **Cheapest:** share the `preview` APK link EAS gives you (anyone with the link
  installs it; Expo Go also works for early tests).
- **Google:** Play Console → **Internal testing** track (upload the AAB) → add
  tester emails. No review needed for internal track.
- **Apple:** TestFlight → External testing needs a beta review (fast).

### 3.4 Store requirements checklist

- **Google Play Console:** one-time **$25** registration. AAB signed by EAS
  (auto-generated keystore). Fill store listing + privacy policy URL.
- **Apple Developer Program:** **$99/year**. App icon, screenshots, privacy
  policy; `NSCameraUsageDescription`, `NSPhotoLibraryUsageDescription`,
  `NSLocationWhenInUseUsageDescription` are already in `app.json`.
- **Phone OTP flow:** app must offer a fallback (email) in case SMS is flaky —
  already implemented in `mobile/src/app/auth.tsx`.
- **Push notifications:** `app.json` already configures
  `expo-notifications` with a default channel. Production push requires the
  EAS `projectId` from step 3.1.

---

## Phase 4 — Go live checklist

- [ ] `supabase db push` applied cleanly
- [ ] `send-push` + `telegram-bot` + `telegram-notify` deployed, secrets set
- [ ] Telegram webhook registered with `secret_token` (`supabase/functions/README.md`)
- [ ] SMS provider configured (OTP actually delivered to phones)
- [ ] Email provider (Resend/SMTP) configured
- [ ] Redirect URLs include production domain + `addisfurnish://`
- [ ] Web app deployed and reachable on your domain over HTTPS
- [ ] Mobile builds exist for Android + iOS; testers have a build
- [ ] `.env` confirmed untracked; anon key rotated before going public
- [ ] Privacy policy + terms live and linked in stores
- [ ] Supabase upgraded to Pro if you expect traffic (backups + no pause)

---

## Env var reference

| Where | Variable | Required | Notes |
|---|---|---|---|
| `web/.env` | `VITE_SUPABASE_URL` | ✅ | Public project URL |
| `web/.env` | `VITE_SUPABASE_PUBLISHABLE_KEY` | ✅ | Public anon/publishable key |
| `web/.env` | `VITE_SITE_URL` | optional | Production domain, e.g. `https://addisfurnish.vercel.app` (social share image) |
| `web/.env` | `SUPABASE_SERVICE_ROLE_KEY` | server-only | Secret — never in client bundles |
| `web/.env` | `VITE_TELEGRAM_BOT_USERNAME` | telegram only | Bot username, no `@`. Public; hides the Connect button when unset |
| `mobile/.env` | `EXPO_PUBLIC_SUPABASE_URL` | ✅ | Public project URL |
| `mobile/.env` | `EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | ✅ | Public anon/publishable key |
| `mobile/.env` | `EXPO_PUBLIC_TELEGRAM_BOT_USERNAME` | telegram only | Same value as the web one |
| edge fn | `SUPABASE_URL` | ✅ | Set via `supabase secrets set` |
| edge fn | `SUPABASE_SERVICE_ROLE_KEY` | ✅ | Secret |
| edge fn | `TELEGRAM_BOT_TOKEN` | telegram only | BotFather token — secret |
| edge fn | `TELEGRAM_CHANNEL_ID` | telegram only | e.g. `@addisfurnish_listings`; bot must be admin |
| edge fn | `TELEGRAM_WEBHOOK_SECRET` | telegram only | Authenticates Telegram's webhook calls — secret |
| edge fn | `SITE_URL` | telegram only | Public origin used to link alerts back to a listing |
| edge fn | `EXPO_ACCESS_TOKEN` | optional | Expo push API scoping |

---

## Estimated costs (MVP, monthly)

| Item | Cost |
|---|---|
| Supabase Free tier | $0 (upgrade to Pro ~$25/mo for backups) |
| Vercel Hobby / Cloudflare Pages + domain | ~$0–$10/mo |
| SMS (Ethiopian gateway) | pay-per-message (~$0.05–$0.10) |
| Resend email | free tier (3,000/mo) |
| Google Play | $25 one-time |
| Apple Developer | $99/yr |
| EAS builds / Expo push | free tier generous |
