// Argus analytics ping worker — implements shared/specs/analytics-ping-v1.md.
//
// Privacy rules (non-negotiable, spec §1/§5):
//   - The payload is exactly { install_id, platform }; extra fields are rejected.
//   - Only the UTC *date* (YYYY-MM-DD) is stored — never a raw timestamp.
//   - Never read, store, or log IP addresses (CF-Connecting-IP), User-Agent,
//     or any other request headers. The only headers inspected are
//     Content-Type / Content-Length (request validation) and Authorization
//     (stats endpoint auth).
//
// The module is plain ESM with no Cloudflare-specific imports so the pure
// helpers can be unit-tested under `node --test` (see infra/tests/).

const MAX_BODY_BYTES = 256;
const PLATFORMS = ["macos", "linux", "windows", "ios", "android"];
const PLATFORM_SET = new Set(PLATFORMS);
const UUIDV4_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const PURGE_AFTER_DAYS = 180;

const UPSERT_SQL = `INSERT INTO active_installs (install_id, platform, last_seen_date)
  VALUES (?, ?, ?)
  ON CONFLICT(install_id) DO UPDATE SET
    platform = excluded.platform,
    last_seen_date = excluded.last_seen_date`;
const STATS_SQL = "SELECT platform, COUNT(*) AS n FROM active_installs GROUP BY platform";
const PURGE_SQL = "DELETE FROM active_installs WHERE last_seen_date < ?";

/** Strict UUIDv4 check (either hex case), per spec §3. */
export function isValidUUIDv4(value) {
  return typeof value === "string" && UUIDV4_PATTERN.test(value);
}

/**
 * Constant-time string comparison for bearer tokens. Runs over the full
 * length of the longer input regardless of where a mismatch occurs.
 */
export function constantTimeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const encoder = new TextEncoder();
  const bytesA = encoder.encode(a);
  const bytesB = encoder.encode(b);
  let diff = bytesA.length ^ bytesB.length;
  const max = Math.max(bytesA.length, bytesB.length);
  for (let i = 0; i < max; i++) {
    const x = i < bytesA.length ? bytesA[i] : 0;
    const y = i < bytesB.length ? bytesB[i] : 0;
    diff |= x ^ y;
  }
  return diff === 0;
}

/** UTC calendar date (YYYY-MM-DD) — day granularity ONLY, never a timestamp. */
export function utcDateString(date = new Date()) {
  return date.toISOString().slice(0, 10);
}

function jsonResponse(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function bearerToken(request) {
  const header = request.headers.get("Authorization") ?? "";
  if (!header.startsWith("Bearer ")) return "";
  return header.slice("Bearer ".length).trim();
}

/**
 * Reads at most `maxBytes` of the request body. Returns null when the body
 * exceeds the cap (checked via Content-Length when present, then enforced
 * while streaming so an oversized body is never fully buffered).
 */
async function readBodyCapped(request, maxBytes) {
  const lengthHeader = request.headers.get("Content-Length");
  if (lengthHeader !== null) {
    const contentLength = Number(lengthHeader);
    if (Number.isFinite(contentLength) && contentLength > maxBytes) return null;
  }
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return null;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock?.();
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(merged);
}

/**
 * POST /v1/ping — validates the spec-minimal payload and upserts
 * (install_id, platform, last_seen_date). Returns 204 with an empty body.
 * `now` is injectable for deterministic tests.
 */
export async function handlePing(request, env, now = new Date()) {
  const contentType = (request.headers.get("Content-Type") ?? "").toLowerCase();
  if (!contentType.startsWith("application/json")) {
    return new Response("Expected Content-Type: application/json", { status: 415 });
  }

  const rawBody = await readBodyCapped(request, MAX_BODY_BYTES);
  if (rawBody === null) {
    return new Response("Body too large", { status: 400 });
  }

  let payload;
  try {
    payload = JSON.parse(rawBody);
  } catch {
    return new Response("Malformed JSON", { status: 400 });
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return new Response("Expected a JSON object", { status: 400 });
  }

  // Exact key set — anything extra (or missing) is rejected with 400.
  const keys = Object.keys(payload);
  if (keys.length !== 2 || !keys.includes("install_id") || !keys.includes("platform")) {
    return new Response("Payload must contain exactly install_id and platform", { status: 400 });
  }

  const { install_id: installID, platform } = payload;
  if (!isValidUUIDv4(installID)) {
    return new Response("install_id must be a UUIDv4", { status: 400 });
  }
  if (typeof platform !== "string" || !PLATFORM_SET.has(platform)) {
    return new Response("platform is not supported", { status: 400 });
  }

  // Normalize case so one UUID can never occupy two rows (spec §5 dedupe).
  const normalizedID = installID.toLowerCase();
  const lastSeenDate = utcDateString(now);

  // Binds exactly (install_id, platform, YYYY-MM-DD) — nothing else, ever.
  await env.DB.prepare(UPSERT_SQL).bind(normalizedID, platform, lastSeenDate).run();

  return new Response(null, { status: 204 });
}

/**
 * GET /v1/stats — bearer-gated aggregate counts for internal use.
 * Auth uses a constant-time comparison against env.STATS_TOKEN and fails
 * closed when the token is not configured.
 */
export async function handleStats(request, env, now = new Date()) {
  const expected = env.STATS_TOKEN;
  if (typeof expected !== "string" || expected.length === 0) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (!constantTimeEqual(bearerToken(request), expected)) {
    return new Response("Unauthorized", { status: 401 });
  }

  const { results } = await env.DB.prepare(STATS_SQL).all();
  const byPlatform = Object.fromEntries(PLATFORMS.map((p) => [p, 0]));
  let total = 0;
  for (const row of results ?? []) {
    if (Object.hasOwn(byPlatform, row.platform)) {
      byPlatform[row.platform] = row.n;
      total += row.n;
    }
  }
  return jsonResponse(200, {
    total,
    by_platform: byPlatform,
    generated_date: utcDateString(now),
  });
}

/**
 * Deletes rows whose last_seen_date is older than the 180-day retention
 * window (spec §5). The cutoff is computed from the injectable `now` and
 * bound as a parameter so tests are fully deterministic.
 */
export async function purgeInactive(env, now = new Date()) {
  const cutoffMs = now.getTime() - PURGE_AFTER_DAYS * 24 * 60 * 60 * 1000;
  const cutoff = utcDateString(new Date(cutoffMs));
  return env.DB.prepare(PURGE_SQL).bind(cutoff).run();
}

async function fetchHandler(request, env, _ctx) {
  const url = new URL(request.url);
  if (request.method === "POST" && url.pathname === "/v1/ping") {
    return handlePing(request, env);
  }
  if (request.method === "GET" && url.pathname === "/v1/stats") {
    return handleStats(request, env);
  }
  return new Response("Not found", { status: 404 });
}

async function scheduledHandler(_controller, env, ctx) {
  const purge = purgeInactive(env);
  if (ctx && typeof ctx.waitUntil === "function") {
    ctx.waitUntil(purge);
  } else {
    await purge;
  }
}

export default { fetch: fetchHandler, scheduled: scheduledHandler };
