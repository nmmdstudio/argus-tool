// Tier 2 signaling router — validates and dispatches WebSocket upgrades to
// the per-room Durable Object. Room IDs are pairing-code style tokens; the
// router never logs them beyond what the runtime itself records.

import { SignalingRoom } from "./room.mjs";

export { SignalingRoom };

const ROOM_ID_PATTERN = /^[a-zA-Z0-9_-]{8,64}$/;
const ROUTE_PATTERN = /^\/v1\/rooms\/([^/]+)\/ws$/;

async function fetchHandler(request, env, _ctx) {
  const url = new URL(request.url);
  const match = url.pathname.match(ROUTE_PATTERN);
  if (!match) {
    return new Response("Not found", { status: 404 });
  }
  const roomId = match[1];
  if (!ROOM_ID_PATTERN.test(roomId)) {
    return new Response("Invalid room id", { status: 400 });
  }
  const role = url.searchParams.get("role");
  if (role !== "host" && role !== "viewer") {
    return new Response("role must be host or viewer", { status: 400 });
  }
  if (request.headers.get("Upgrade") !== "websocket") {
    return new Response("Expected a WebSocket upgrade", { status: 426 });
  }
  const id = env.SIGNALING_ROOM.idFromName(roomId);
  const stub = env.SIGNALING_ROOM.get(id);
  return stub.fetch(request);
}

export default { fetch: fetchHandler };
