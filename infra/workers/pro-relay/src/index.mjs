// Tier 3 pro relay router — Pro-license gate + WebSocket upgrade dispatch.
// The relay itself is stateless; this router is the only auth checkpoint.

import { StatelessRelay } from "./relay.mjs";

export { StatelessRelay };

const SESSION_ID_PATTERN = /^[a-zA-Z0-9_-]{8,64}$/;
const ROUTE_PATTERN = /^\/v1\/relay\/([^/]+)\/ws$/;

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

/**
 * Pro-license gate seam. Today: constant-time compare of the bearer token
 * against env.PRO_RELAY_TOKEN. Later: swap this function's body for a Lemon
 * Squeezy / Paddle license verification without touching the router.
 *
 * Fails closed: unconfigured token, missing bearer, or mismatch => false.
 */
export function verifyProToken(request, env) {
  const expected = env.PRO_RELAY_TOKEN;
  if (typeof expected !== "string" || expected.length === 0) return false;
  const header = request.headers.get("Authorization") ?? "";
  if (!header.startsWith("Bearer ")) return false;
  const token = header.slice("Bearer ".length).trim();
  if (token.length === 0) return false;
  return constantTimeEqual(token, expected);
}

async function fetchHandler(request, env, _ctx) {
  const url = new URL(request.url);
  const match = url.pathname.match(ROUTE_PATTERN);
  if (!match) {
    return new Response("Not found", { status: 404 });
  }
  const sessionId = match[1];
  if (!SESSION_ID_PATTERN.test(sessionId)) {
    return new Response("Invalid session id", { status: 400 });
  }
  const role = url.searchParams.get("role");
  if (role !== "host" && role !== "viewer") {
    return new Response("role must be host or viewer", { status: 400 });
  }
  if (!verifyProToken(request, env)) {
    return new Response("Unauthorized", { status: 401 });
  }
  if (request.headers.get("Upgrade") !== "websocket") {
    return new Response("Expected a WebSocket upgrade", { status: 426 });
  }
  const id = env.STATELESS_RELAY.idFromName(sessionId);
  const stub = env.STATELESS_RELAY.get(id);
  return stub.fetch(request);
}

export default { fetch: fetchHandler };
