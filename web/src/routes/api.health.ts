import { createFileRoute } from "@tanstack/react-router";

/**
 * GET /api/health — proves the backend this deployment talks to is actually
 * alive, and keeps it that way.
 *
 * Why this exists: the Supabase project behind this app was on the free plan
 * and silently disappeared (its DNS record stopped resolving), so the site
 * kept serving 200s while every query failed. A 200 home page tells you
 * nothing. This endpoint answers the only question that matters — can we
 * reach the database, the auth service and storage from this deployment?
 *
 * It is also wired to a Vercel cron (web/vercel.json). Free-plan Supabase
 * projects pause after a week without activity, which is exactly how this
 * outage happened; one authenticated request a day is enough to stop the
 * clock. Do not remove the cron without replacing it.
 *
 * Response shape (never contains secrets):
 *   {
 *     ok: boolean,
 *     checkedAt: ISO string,
 *     checks: { [name]: { ok, status?, ms, detail? } },
 *     hints: string[]
 *   }
 * 200 when every check passes, 503 otherwise.
 */

const PROBE_TIMEOUT_MS = 5000;

type ProbeResult = {
  ok: boolean;
  /** True when the host answered at all, even with an error status. */
  reachable: boolean;
  status?: number;
  ms: number;
  detail?: string | undefined;
};

/** Runs one HTTP probe and swallows every failure mode into a result. */
async function probe(url: string, headers: Record<string, string>): Promise<ProbeResult> {
  const started = Date.now();
  try {
    const res = await fetch(url, {
      headers,
      signal: AbortSignal.timeout(PROBE_TIMEOUT_MS),
    });
    // Drain so the connection can be reused instead of leaking.
    await res.body?.cancel().catch(() => undefined);
    return {
      ok: res.ok,
      reachable: true,
      status: res.status,
      ms: Date.now() - started,
      detail: res.ok
        ? undefined
        : (await res.text().catch(() => "")).slice(0, 200) || res.statusText,
    };
  } catch (err) {
    const cause =
      err instanceof Error ? (err.cause as { code?: string } | undefined)?.code : undefined;
    const message = err instanceof Error ? err.message : String(err);
    return {
      ok: false,
      reachable: false,
      ms: Date.now() - started,
      detail: cause ? `${message} (${cause})` : message,
    };
  }
}

function readConfig() {
  // VITE_* names are inlined at build time; the plain names are what the
  // server runtime sees. Prefer the server values and fall back to the
  // inlined ones so a deployment missing one of the two still reports.
  const url = process.env["SUPABASE_URL"] || import.meta.env["VITE_SUPABASE_URL"];
  const key =
    process.env["SUPABASE_SERVICE_ROLE_KEY"] ||
    process.env["SUPABASE_PUBLISHABLE_KEY"] ||
    import.meta.env["VITE_SUPABASE_PUBLISHABLE_KEY"];
  return { url, key };
}

export const Route = createFileRoute("/api/health")({
  server: {
    handlers: {
      GET: async () => {
        const { url, key } = readConfig();
        const checkedAt = new Date().toISOString();

        const empty = (detail: string) => ({
          ok: false,
          reachable: false,
          status: 200,
          ms: 0,
          detail,
        });

        if (!url || !key) {
          return Response.json(
            {
              ok: false,
              checkedAt,
              checks: {
                config: empty(
                  `Missing ${!url ? "SUPABASE_URL" : "SUPABASE_SERVICE_ROLE_KEY/SUPABASE_PUBLISHABLE_KEY"}`,
                ),
              },
              hints: ["Set the Supabase variables in the Vercel project and redeploy."],
            },
            { status: 503, headers: { "Cache-Control": "no-store" } },
          );
        }

        // The key type matters: the service role key is a bearer JWT, the new
        // sb_secret_* keys are opaque and must not be sent as a bearer token.
        const headers: Record<string, string> = { apikey: key };
        if (key.startsWith("eyJ")) headers["Authorization"] = `Bearer ${key}`;

        const [host, auth, rest, storage] = await Promise.all([
          // Root of the project host: any HTTP status proves DNS + TLS work,
          // a thrown fetch means the project is gone.
          probe(new URL(url).origin, headers),
          probe(`${url}/auth/v1/health`, headers),
          // A real table read: proves the schema is deployed, not just that
          // PostgREST is up.
          probe(`${url}/rest/v1/profiles?select=id&limit=1`, headers),
          probe(`${url}/storage/v1/bucket`, headers),
        ]);

        const dns = { ...host, ok: host.reachable };
        const checks = { dns, auth, rest, storage };
        const ok = auth.ok && rest.ok && storage.ok;
        const hints: string[] = [];

        if (!dns.ok) {
          hints.push(
            "The Supabase host does not resolve. The project was deleted or is suspended — restore it in the Supabase dashboard, then redeploy.",
          );
        } else if (!auth.ok && !rest.ok) {
          hints.push(
            "Supabase is reachable but rejecting the configured keys. Rotate them and redeploy.",
          );
        }
        if (dns.ok && !rest.ok && auth.ok) {
          hints.push(
            "Database reachable but the schema is missing or RLS blocks the probe — run supabase db push.",
          );
        }
        if (dns.ok && rest.ok && !storage.ok) {
          hints.push("Storage buckets missing — the migrations that create them did not run.");
        }

        return Response.json(
          { ok, checkedAt, checks, hints },
          { status: ok ? 200 : 503, headers: { "Cache-Control": "no-store" } },
        );
      },
    },
  },
});
