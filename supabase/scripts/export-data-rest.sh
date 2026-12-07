#!/usr/bin/env bash
#
# Export every row the REST API exposes to JSON, plus the auth user list, into
# a timestamped tarball.
#
# This is the fallback backup: it needs no database password and no direct
# Postgres connection — only the project URL and the service role key, which
# the app already has. It captures DATA, not schema (schema lives in
# supabase/migrations/ and can always be rebuilt) and it cannot export password
# hashes. `supabase/scripts/backup-db.yml`'s pg_dump path is the better backup;
# this one exists so a copy of the data exists even when nobody has set the
# database password yet.
#
# Usage:
#   SUPABASE_URL=https://<ref>.supabase.co \
#   SUPABASE_SERVICE_ROLE_KEY=<key> \
#   ./supabase/scripts/export-data-rest.sh [output-dir]
#
# Default output dir: ./backups
#
# Notes:
#   * Tables and views are discovered from the PostgREST OpenAPI document, so a
#     new migration is picked up without editing this script.
#   * Rows are paged with Range headers (1000 at a time). PostgREST does not
#     guarantee an order across pages, so a table with >1000 rows may miss or
#     repeat a row; every table's row count is printed so a suspiciously round
#     number is visible.
#   * Service role bypasses RLS, so private tables (messages, notifications)
#     are included — this file is as sensitive as the database itself.

set -euo pipefail

: "${SUPABASE_URL:?Set SUPABASE_URL}"
: "${SUPABASE_SERVICE_ROLE_KEY:?Set SUPABASE_SERVICE_ROLE_KEY}"

out_dir="${1:-./backups}"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$out_dir"

# New sb_secret_* keys are opaque; legacy keys are JWTs and must be sent as a
# bearer token as well as apikey.
auth=(-H "apikey: $SUPABASE_SERVICE_ROLE_KEY")
case "$SUPABASE_SERVICE_ROLE_KEY" in
  eyJ*) auth+=(-H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY") ;;
esac

echo "→ discovering tables"
curl -fsS "$SUPABASE_URL/rest/v1/" "${auth[@]}" \
  | jq -r '.definitions | keys[]' > "$work/tables.txt"

total=0
rows_total=0
while read -r table; do
  [ -n "$table" ] || continue
  offset=0
  count=0
  : > "$work/$table.jsonl"
  while :; do
    end=$((offset + 999))
    page="$(curl -fsS "$SUPABASE_URL/rest/v1/$table?select=*" "${auth[@]}" \
      -H "Range: $offset-$end" -H "Range-Unit: items")"
    n="$(printf '%s' "$page" | jq 'length')"
    printf '%s' "$page" | jq -c '.[]' >> "$work/$table.jsonl"
    count=$((count + n))
    [ "$n" -eq 1000 ] || break
    offset=$((offset + 1000))
  done
  # Rewrap the JSONL as a real array so consumers don't need special handling.
  jq -s '.' "$work/$table.jsonl" > "$work/$table.json"
  rm -f "$work/$table.jsonl"
  printf '  %-32s %s rows\n' "$table" "$count"
  total=$((total + 1))
  rows_total=$((rows_total + count))
done < "$work/tables.txt"

echo "→ exporting auth users (no password hashes — GoTrue never exposes them)"
: > "$work/auth_users.json"
page=1
while :; do
  body="$(curl -fsS "$SUPABASE_URL/auth/v1/admin/users?page=$page&per_page=1000" "${auth[@]}")"
  n="$(printf '%s' "$body" | jq '.users | length')"
  jq -c '.users[]' <<< "$body" >> "$work/auth_users.jsonl" 2>/dev/null || true
  [ "$n" -eq 1000 ] || break
  page=$((page + 1))
done
if [ -f "$work/auth_users.jsonl" ]; then
  jq -s '.' "$work/auth_users.jsonl" > "$work/auth_users.json"
  rm -f "$work/auth_users.jsonl"
fi
users="$(jq 'length' "$work/auth_users.json")"
echo "  auth users                       $users rows"

archive="$out_dir/addishome-rest-$stamp.tar.gz"
tar -czf "$archive" -C "$work" .
echo
echo "✓ $total tables, $rows_total rows, $users auth users"
echo "✓ $archive ($(du -h "$archive" | cut -f1))"
echo
echo "Keep this file off public storage: it contains every message, phone number"
echo "and verification document path in the database."
