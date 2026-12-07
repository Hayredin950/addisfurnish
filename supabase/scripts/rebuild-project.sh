#!/usr/bin/env bash
#
# Rebuild the AddisHome backend on a fresh Supabase project and point every
# app at it.
#
# Use this when the project behind the app is gone for good — the paused-project
# page in the dashboard has no "Resume" button, or the dashboard no longer lists
# it. If the project is merely paused (paused projects stay restorable for a
# year, data intact), do NOT use this: open
# https://supabase.com/dashboard/organizations, pick the paused project and
# press "Resume project". That is always the better outcome.
#
# What this does, in order:
#   1. Verifies the new project and pulls its API keys.
#   2. Links the CLI and applies all 40 migrations (schema, RLS, buckets, seed
#      categories/attributes, RPCs, triggers).
#   3. Pushes the edge-function secrets from supabase/functions/.env and
#      deploys every function (verify_jwt flags come from supabase/config.toml).
#   4. Sets the auth site URL + redirect allow-list through the Management API.
#   5. Rewrites the project ref/keys in web/.env, web/.env.local,
#      mobile/eas.json and supabase/config.toml.
#   6. With VERCEL_TOKEN set: updates the Vercel env vars and redeploys.
#
# Usage:
#   SUPABASE_ACCESS_TOKEN=sbp_xxx \
#   PROJECT_REF=abcdefghijklmnopqrst \
#   DB_PASSWORD='...' \
#   VERCEL_TOKEN=vcp_xxx \
#   ./supabase/scripts/rebuild-project.sh
#
# Get SUPABASE_ACCESS_TOKEN at https://supabase.com/dashboard/account/tokens.
# DB_PASSWORD is the database password chosen when the project was created
# (Project Settings → Database → Reset database password if it is lost).
#
# Prerequisites: supabase CLI, curl, jq, python3 — all present on a dev machine.

set -euo pipefail

: "${SUPABASE_ACCESS_TOKEN:?Set SUPABASE_ACCESS_TOKEN (supabase.com/dashboard/account/tokens)}"
: "${PROJECT_REF:?Set PROJECT_REF to the new Supabase project ref}"
: "${DB_PASSWORD:?Set DB_PASSWORD to the new project's database password}"

SITE_URL="${SITE_URL:-https://addisfurnish.vercel.app}"
VERCEL_PROJECT="${VERCEL_PROJECT:-addisfurnish}"
API="https://api.supabase.com/v1"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

step() { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }

api() {
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS -X "$method" "$API$path" \
      -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" \
      -H "Content-Type: application/json" \
      -d "$body"
  else
    curl -sS -X "$method" "$API$path" -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN"
  fi
}

step "Verifying project $PROJECT_REF"
project="$(api GET "/projects/$PROJECT_REF")"
if ! printf '%s' "$project" | jq -e '.id' >/dev/null 2>&1; then
  warn "Management API did not return a project:"
  printf '%s\n' "$project" | jq -r '.message // .' 2>/dev/null || printf '%s\n' "$project"
  exit 1
fi
printf '  name: %s\n  region: %s\n' \
  "$(printf '%s' "$project" | jq -r '.name')" \
  "$(printf '%s' "$project" | jq -r '.region')"

step "Reading API keys"
keys="$(api GET "/projects/$PROJECT_REF/api-keys?reveal=true")"
ANON_KEY="$(printf '%s' "$keys" | jq -r '.[] | select(.name=="publishable" or .name=="anon") | .api_key' | head -n1)"
SERVICE_KEY="$(printf '%s' "$keys" | jq -r '.[] | select(.name=="secret" or .name=="service_role") | .api_key' | head -n1)"
if [ -z "$ANON_KEY" ] || [ -z "$SERVICE_KEY" ]; then
  warn "Could not read both keys. Raw response:"
  printf '%s\n' "$keys"
  exit 1
fi
printf '  publishable: %s…\n  secret:      %s…\n' "${ANON_KEY:0:12}" "${SERVICE_KEY:0:12}"

step "Linking the CLI"
supabase link --project-ref "$PROJECT_REF" --password "$DB_PASSWORD"

step "Applying migrations"
# --include-all so a timestamp that sorts before an already-applied one is not
# skipped; on an empty project every migration applies regardless.
supabase db push --linked --include-all

step "Deploying edge functions"
if [ -f supabase/functions/.env ]; then
  supabase secrets set --env-file supabase/functions/.env
else
  warn "supabase/functions/.env is missing — deploy will fail on missing secrets."
fi
# Re-derive the two built-ins: they must point at the new project, whatever the
# .env file says.
supabase secrets set SUPABASE_URL="https://$PROJECT_REF.supabase.co" \
  SUPABASE_SERVICE_ROLE_KEY="$SERVICE_KEY" SITE_URL="$SITE_URL"

for dir in supabase/functions/*/; do
  name="$(basename "$dir")"
  case "$name" in _shared|node_modules) continue;; esac
  [ -f "$dir/index.ts" ] || continue
  printf '  → %s\n' "$name"
  supabase functions deploy "$name" --project-ref "$PROJECT_REF"
done

step "Configuring auth"
# Without this, password-reset and OAuth links bounce to localhost.
auth_body="$(jq -n --arg site "$SITE_URL" --arg list "$SITE_URL,https://www.addisfurnish.vercel.app,addisfurnish://,http://localhost:8080,http://localhost:8081/**" \
  '{site_url: $site, uri_allow_list: $list}')"
api PATCH "/projects/$PROJECT_REF/config/auth" "$auth_body" | jq -r '.site_url // .message // "ok"' | sed 's/^/  site_url: /'

step "Rewriting local config"
python3 - "$PROJECT_REF" "$ANON_KEY" "$SERVICE_KEY" <<'PY'
import json, pathlib, re, sys

ref, anon, service = sys.argv[1], sys.argv[2], sys.argv[3]
url = f"https://{ref}.supabase.co"

def swap_env(path: pathlib.Path) -> None:
    if not path.exists():
        return
    text = path.read_text()
    values = {
        "VITE_SUPABASE_URL": url,
        "SUPABASE_URL": url,
        "VITE_SUPABASE_PUBLISHABLE_KEY": anon,
        "SUPABASE_PUBLISHABLE_KEY": anon,
        "SUPABASE_SERVICE_ROLE_KEY": service,
    }
    for key, value in values.items():
        pattern = re.compile(rf"^{key}=.*$", re.MULTILINE)
        if pattern.search(text):
            text = pattern.sub(f"{key}={value}", text)
        else:
            text += f"\n{key}={value}\n"
    path.write_text(text)
    print(f"  updated {path}")

swap_env(pathlib.Path("web/.env"))
swap_env(pathlib.Path("web/.env.local"))
swap_env(pathlib.Path("supabase/functions/.env"))

eas = pathlib.Path("mobile/eas.json")
if eas.exists():
    text = eas.read_text()
    text = re.sub(r'"EXPO_PUBLIC_SUPABASE_URL":\s*"[^"]*"', f'"EXPO_PUBLIC_SUPABASE_URL": "{url}"', text)
    text = re.sub(r'"EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY":\s*"[^"]*"', f'"EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY": "{anon}"', text)
    eas.write_text(text)
    json.loads(text)  # fail loudly rather than ship broken JSON
    print(f"  updated {eas}")

config = pathlib.Path("supabase/config.toml")
if config.exists():
    text = re.sub(r'^project_id = ".*"$', f'project_id = "{ref}"', config.read_text(), flags=re.MULTILINE)
    config.write_text(text)
    print(f"  updated {config}")
PY

step "Updating Vercel environment"
url="https://$PROJECT_REF.supabase.co"
if [ -z "${VERCEL_TOKEN:-}" ]; then
  warn "VERCEL_TOKEN not set — set these in the Vercel dashboard and redeploy:"
  printf '  VITE_SUPABASE_URL=%s\n  VITE_SUPABASE_PUBLISHABLE_KEY=%s\n  SUPABASE_URL=%s\n  SUPABASE_PUBLISHABLE_KEY=%s\n  SUPABASE_SERVICE_ROLE_KEY=%s\n' \
    "$url" "$ANON_KEY" "$url" "$ANON_KEY" "***"
else
  set_vercel_env() {
    curl -sS -X POST "https://api.vercel.com/v10/projects/$VERCEL_PROJECT/env?upsert=true" \
      -H "Authorization: Bearer $VERCEL_TOKEN" \
      -H "Content-Type: application/json" \
      -d "$(jq -n --arg k "$1" --arg v "$2" '{key: $k, value: $v, type: "encrypted", target: ["production", "preview"]}')" \
      | jq -r 'if .error then "  ✗ " + .error.message else "  ✓ " + (.key // "ok") end'
  }
  set_vercel_env VITE_SUPABASE_URL "$url"
  set_vercel_env SUPABASE_URL "$url"
  set_vercel_env VITE_SUPABASE_PUBLISHABLE_KEY "$ANON_KEY"
  set_vercel_env SUPABASE_PUBLISHABLE_KEY "$ANON_KEY"
  set_vercel_env SUPABASE_SERVICE_ROLE_KEY "$SERVICE_KEY"
  warn "Vercel env vars only take effect on the next build. Push to main, or run:"
  warn "  vercel --prod --token \$VERCEL_TOKEN"
fi

step "Done — verify"
cat <<EOF
  Health check : https://addisfurnish.vercel.app/api/health   (expect {"ok":true})
  Database     : https://supabase.com/dashboard/project/$PROJECT_REF/editor
  Next steps   :
    * Redeploy the web app so the new keys are baked into the build.
    * Rebuild the mobile app (mobile/eas.json is updated; OTA builds are not).
    * Add these repo secrets so the guardrails work:
        SUPABASE_DB_URL = Session pooler connection string (for backups)
    * Confirm the daily keep-alive cron is live:
        vercel crons ls --token \$VERCEL_TOKEN
EOF
