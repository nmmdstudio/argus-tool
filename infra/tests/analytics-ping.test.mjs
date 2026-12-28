import test from "node:test";
import assert from "node:assert/strict";
import worker, {
  handlePing,
  handleStats,
  purgeInactive,
  isValidUUIDv4,
  constantTimeEqual,
  utcDateString,
} from "../workers/analytics-ping/src/index.mjs";
import { makeFakeD1 } from "./helpers.mjs";

const NOW = new Date("2025-12-01T15:30:00.000Z");
const VALID_UUID = "550e8400-e29b-41d4-a716-446655440000";
const STATS_TOKEN = "stats-secret-token";

function pingRequest(body, headers = {}) {
  return new Request("https://ping.example.com/v1/ping", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...headers },
    body,
  });
}

function validPayload(overrides = {}) {
  return JSON.stringify({ install_id: VALID_UUID, platform: "macos", ...overrides });
}

function statsRequest(token) {
  const headers = token === undefined ? {} : { Authorization: `Bearer ${token}` };
  return new Request("https://ping.example.com/v1/stats", { headers });
}

// ---------------------------------------------------------------------------
// POST /v1/ping — happy path
// ---------------------------------------------------------------------------

test("ping accepts all five platforms (incl. linux) and returns 204 empty", async () => {
  for (const platform of ["macos", "linux", "windows", "ios", "android"]) {
    const env = { DB: makeFakeD1() };
    const res = await handlePing(pingRequest(validPayload({ platform })), env, NOW);
    assert.equal(res.status, 204, `platform ${platform}`);
    assert.equal(await res.text(), "", "204 must have an empty body");
  }
});

test("ping upsert binds ONLY (install_id, platform, YYYY-MM-DD) — no IP/UA/headers", async () => {
  const DB = makeFakeD1();
  const env = { DB };
  const req = pingRequest(validPayload(), {
    "CF-Connecting-IP": "203.0.113.7",
    "User-Agent": "sentinel-agent/1.0",
    "X-Forwarded-For": "198.51.100.23",
  });
  const res = await handlePing(req, env, NOW);
  assert.equal(res.status, 204);

  assert.equal(DB.calls.bind.length, 1, "exactly one statement execution");
  const args = DB.calls.bind[0];
  assert.equal(args.length, 3, "exactly three bind parameters");
  assert.deepEqual(args, [VALID_UUID, "macos", "2025-12-01"]);

  const serialized = JSON.stringify(args);
  assert.ok(!serialized.includes("203.0.113.7"), "no client IP bound");
  assert.ok(!serialized.includes("198.51.100.23"), "no forwarded IP bound");
  assert.ok(!serialized.includes("sentinel-agent"), "no User-Agent bound");

  assert.match(DB.calls.prepare[0], /INSERT INTO active_installs/);
  assert.match(DB.calls.prepare[0], /ON CONFLICT\(install_id\) DO UPDATE/);
  assert.match(DB.calls.prepare[0], /last_seen_date/);
});

test("ping normalizes uppercase UUIDs so one install cannot occupy two rows", async () => {
  const DB = makeFakeD1();
  const env = { DB };
  const res = await handlePing(
    pingRequest(JSON.stringify({ install_id: VALID_UUID.toUpperCase(), platform: "linux" })),
    env,
    NOW,
  );
  assert.equal(res.status, 204);
  assert.deepEqual(DB.calls.bind[0], [VALID_UUID, "linux", "2025-12-01"]);
});

test("ping accepts Content-Type with charset parameter", async () => {
  const env = { DB: makeFakeD1() };
  const res = await handlePing(
    pingRequest(validPayload(), { "Content-Type": "application/json; charset=utf-8" }),
    env,
    NOW,
  );
  assert.equal(res.status, 204);
});

test("ping enforces the 256-byte body cap at the exact boundary", async () => {
  const base = validPayload();
  assert.ok(base.length < 256);

  // Exactly 256 bytes (trailing whitespace is valid JSON) → accepted.
  const exact = base + " ".repeat(256 - base.length);
  assert.equal(exact.length, 256);
  const okRes = await handlePing(pingRequest(exact), { DB: makeFakeD1() }, NOW);
  assert.equal(okRes.status, 204);

  // 257 bytes → rejected by the size cap (JSON itself is still valid).
  const over = exact + " ";
  const tooBigRes = await handlePing(pingRequest(over), { DB: makeFakeD1() }, NOW);
  assert.equal(tooBigRes.status, 400);

  // Oversized declared up-front via Content-Length → rejected without reading.
  const declaredRes = await handlePing(
    pingRequest(base, { "Content-Length": "1000" }),
    { DB: makeFakeD1() },
    NOW,
  );
  assert.equal(declaredRes.status, 400);
});

// ---------------------------------------------------------------------------
// POST /v1/ping — rejections
// ---------------------------------------------------------------------------

test("ping rejects non-v4 UUIDs with 400", async () => {
  const cases = [
    "550e8400-e29b-11d4-a716-446655440000", // v1 (version digit 1)
    "550e8400-e29b-41d4-7716-446655440000", // invalid variant (7 not in [89ab])
    "not-a-uuid",
    "",
  ];
  for (const id of cases) {
    const env = { DB: makeFakeD1() };
    const res = await handlePing(
      pingRequest(JSON.stringify({ install_id: id, platform: "macos" })),
      env,
      NOW,
    );
    assert.equal(res.status, 400, `install_id=${id}`);
    assert.equal(env.DB.calls.bind.length, 0, "rejected pings must not touch D1");
  }
});

test("ping rejects invalid platforms with 400", async () => {
  for (const platform of ["solaris", "MACOS", "", 42, null]) {
    const env = { DB: makeFakeD1() };
    const res = await handlePing(
      pingRequest(JSON.stringify({ install_id: VALID_UUID, platform })),
      env,
      NOW,
    );
    assert.equal(res.status, 400, `platform=${JSON.stringify(platform)}`);
    assert.equal(env.DB.calls.bind.length, 0);
  }
});

test("ping rejects extra or missing fields with 400", async () => {
  const cases = [
    validPayload({ ip: "1.2.3.4" }), // extra field
    validPayload({ user_agent: "x" }), // extra field
    JSON.stringify({ install_id: VALID_UUID }), // missing platform
    JSON.stringify({ platform: "macos" }), // missing install_id
    JSON.stringify({ install_id: VALID_UUID, platform: "macos", extra: 1 }),
  ];
  for (const body of cases) {
    const env = { DB: makeFakeD1() };
    const res = await handlePing(pingRequest(body), env, NOW);
    assert.equal(res.status, 400, body);
    assert.equal(env.DB.calls.bind.length, 0);
  }
});

test("ping rejects malformed JSON and non-object JSON with 400", async () => {
  for (const body of ["{not json", "[1,2,3]", "null", '"just a string"', ""]) {
    const env = { DB: makeFakeD1() };
    const res = await handlePing(pingRequest(body), env, NOW);
    assert.equal(res.status, 400, JSON.stringify(body));
    assert.equal(env.DB.calls.bind.length, 0);
  }
});

test("ping rejects non-JSON content types with 415", async () => {
  // Explicitly wrong type.
  let res = await handlePing(
    pingRequest(validPayload(), { "Content-Type": "text/plain" }),
    { DB: makeFakeD1() },
    NOW,
  );
  assert.equal(res.status, 415);

  // No Content-Type at all (undici defaults string bodies to text/plain).
  const noType = new Request("https://ping.example.com/v1/ping", {
    method: "POST",
    body: validPayload(),
  });
  res = await handlePing(noType, { DB: makeFakeD1() }, NOW);
  assert.equal(res.status, 415);
});

// ---------------------------------------------------------------------------
// GET /v1/stats
// ---------------------------------------------------------------------------

test("stats rejects missing, wrong, or malformed tokens with 401", async () => {
  const env = { DB: makeFakeD1(), STATS_TOKEN: STATS_TOKEN };

  let res = await handleStats(statsRequest(undefined), env, NOW);
  assert.equal(res.status, 401, "missing Authorization");

  res = await handleStats(statsRequest("wrong-token"), env, NOW);
  assert.equal(res.status, 401, "wrong token");

  res = await handleStats(
    new Request("https://ping.example.com/v1/stats", {
      headers: { Authorization: `Basic ${STATS_TOKEN}` },
    }),
    env,
    NOW,
  );
  assert.equal(res.status, 401, "wrong auth scheme");

  // Fails closed when the token is not configured at all.
  res = await handleStats(statsRequest(STATS_TOKEN), { DB: makeFakeD1() }, NOW);
  assert.equal(res.status, 401, "unconfigured STATS_TOKEN must fail closed");
});

test("stats returns grouped counts with a valid token", async () => {
  const DB = makeFakeD1({
    results: [
      { platform: "macos", n: 3 },
      { platform: "linux", n: 2 },
    ],
  });
  const env = { DB, STATS_TOKEN: STATS_TOKEN };
  const res = await handleStats(statsRequest(STATS_TOKEN), env, NOW);
  assert.equal(res.status, 200);
  assert.match(res.headers.get("Content-Type"), /application\/json/);

  const body = await res.json();
  assert.deepEqual(body, {
    total: 5,
    by_platform: { macos: 3, linux: 2, windows: 0, ios: 0, android: 0 },
    generated_date: "2025-12-01",
  });
});

// ---------------------------------------------------------------------------
// scheduled / purgeInactive — 180-day retention
// ---------------------------------------------------------------------------

test("purgeInactive deletes rows older than the 180-day cutoff", async () => {
  const DB = makeFakeD1();
  const env = { DB };
  await purgeInactive(env, new Date("2025-12-01T00:00:00.000Z"));

  assert.equal(DB.calls.prepare.length, 1);
  assert.match(DB.calls.prepare[0], /DELETE FROM active_installs WHERE last_seen_date </);
  assert.deepEqual(DB.calls.bind[0], ["2025-06-04"], "180 days before 2025-12-01");
});

test("scheduled runs the purge via ctx.waitUntil (and without ctx)", async () => {
  const DB = makeFakeD1();
  const env = { DB };

  let captured;
  const ctx = {
    waitUntil(promise) {
      captured = promise;
    },
  };
  await worker.scheduled(null, env, ctx);
  assert.ok(captured instanceof Promise, "purge must be handed to waitUntil");
  await captured;

  assert.equal(DB.calls.prepare.length, 1);
  assert.match(DB.calls.prepare[0], /DELETE FROM active_installs/);
  assert.match(DB.calls.bind[0][0], /^\d{4}-\d{2}-\d{2}$/, "cutoff is a UTC date");

  // Without a ctx the handler awaits the purge directly.
  const DB2 = makeFakeD1();
  await worker.scheduled(null, { DB: DB2 }, undefined);
  assert.equal(DB2.calls.prepare.length, 1);
});

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

test("isValidUUIDv4 accepts strict v4 in either case and rejects the rest", () => {
  assert.equal(isValidUUIDv4("550e8400-e29b-41d4-a716-446655440000"), true);
  assert.equal(isValidUUIDv4("550E8400-E29B-41D4-A716-446655440000"), true);
  assert.equal(isValidUUIDv4("550e8400-e29b-11d4-a716-446655440000"), false, "v1");
  assert.equal(isValidUUIDv4("550e8400-e29b-51d4-a716-446655440000"), false, "v5");
  assert.equal(isValidUUIDv4("550e8400-e29b-41d4-7716-446655440000"), false, "variant");
  assert.equal(isValidUUIDv4("550e8400e29b41d4a716446655440000"), false, "no hyphens");
  assert.equal(isValidUUIDv4("not-a-uuid"), false);
  assert.equal(isValidUUIDv4(""), false);
  assert.equal(isValidUUIDv4(null), false);
  assert.equal(isValidUUIDv4(42), false);
});

test("constantTimeEqual compares correctly across lengths and types", () => {
  assert.equal(constantTimeEqual("abc", "abc"), true);
  assert.equal(constantTimeEqual("abc", "abd"), false);
  assert.equal(constantTimeEqual("abc", "abcd"), false);
  assert.equal(constantTimeEqual("abcd", "abc"), false);
  assert.equal(constantTimeEqual("", ""), true);
  assert.equal(constantTimeEqual("", "x"), false);
  assert.equal(constantTimeEqual("token", "TOKEN"), false, "case-sensitive");
  assert.equal(constantTimeEqual(null, "x"), false);
  assert.equal(constantTimeEqual("x", undefined), false);
});

test("utcDateString renders day granularity only", () => {
  assert.equal(utcDateString(new Date("2025-12-01T23:59:59.999Z")), "2025-12-01");
  assert.equal(utcDateString(new Date("2025-12-02T00:00:00.000Z")), "2025-12-02");
});

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

test("router dispatches /v1/ping and /v1/stats and 404s everything else", async () => {
  const DB = makeFakeD1();
  const env = { DB, STATS_TOKEN: STATS_TOKEN };

  let res = await worker.fetch(pingRequest(validPayload()), env);
  assert.equal(res.status, 204, "POST /v1/ping");

  res = await worker.fetch(statsRequest(STATS_TOKEN), env);
  assert.equal(res.status, 200, "GET /v1/stats");

  res = await worker.fetch(
    new Request("https://ping.example.com/v1/ping", { method: "GET" }),
    env,
  );
  assert.equal(res.status, 404, "wrong method");

  res = await worker.fetch(
    new Request("https://ping.example.com/v1/unknown", { method: "POST" }),
    env,
  );
  assert.equal(res.status, 404, "unknown route");
});
