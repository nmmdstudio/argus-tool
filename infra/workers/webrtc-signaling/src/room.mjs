// SignalingRoom Durable Object — Tier 2 WebRTC signaling
// (shared/specs/sync-protocol-v1.md §1, Tier 2 row).
//
// Privacy rules:
//   - Room state is EPHEMERAL and in-memory only. This class never calls
//     state.storage — no SDP, ICE, or telemetry is ever persisted.
//   - Messages are forwarded verbatim to the other peer; the room inspects
//     only the small type/size envelope, never the payload contents.
//   - Max 2 participants (one host, one viewer), 5-minute idle TTL.
//
// Written as a plain class (constructor `(state, env)`, `fetch(request)`)
// instead of extending `cloudflare:workers` DurableObject so the exact same
// file runs in production and under `node --test` (see infra/tests/).

const MAX_MESSAGE_BYTES = 16 * 1024;
const ROOM_TTL_MS = 5 * 60 * 1000;
const MAX_PARTICIPANTS = 2;
const ALLOWED_TYPES = new Set(["offer", "answer", "ice_candidate", "ping"]);

const WS_OPEN = 1;
const CLOSE_NORMAL = 1000; // room expired / normal teardown
const CLOSE_UNSUPPORTED_DATA = 1003; // malformed JSON / unknown message type
const CLOSE_TOO_LARGE = 1009; // frame over 16 KB
const CLOSE_ROOM_CONFLICT = 4003; // duplicate role / room full (app-specific)

function byteLength(data) {
  if (typeof data === "string") return new TextEncoder().encode(data).length;
  if (data instanceof ArrayBuffer) return data.byteLength;
  if (ArrayBuffer.isView(data)) return data.byteLength;
  return 0;
}

function isOpen(socket) {
  return Boolean(socket) && socket.readyState === WS_OPEN;
}

export class SignalingRoom {
  constructor(state, env, now = () => Date.now()) {
    this.state = state;
    this.env = env;
    this.now = now;
    /** @type {Map<string, { socket: object, joinedAt: number }>} role -> entry */
    this.participants = new Map();
    this.expiresAt = 0;
  }

  async fetch(request) {
    this.resetIfExpired();
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("Expected a WebSocket upgrade", { status: 426 });
    }
    const role = new URL(request.url).searchParams.get("role");
    if (role !== "host" && role !== "viewer") {
      return new Response("role must be host or viewer", { status: 400 });
    }
    if (this.participants.has(role) || this.participants.size >= MAX_PARTICIPANTS) {
      return new Response("Room already has that participant", { status: 409 });
    }
    // Runtime-only path: WebSocketPair exists on Cloudflare, not in Node.
    // Tests exercise acceptSocket/onMessage directly with fake sockets.
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    this.acceptSocket(role, server);
    return new Response(null, { status: 101, webSocket: client });
  }

  /**
   * Registers a server-side socket for a role. Returns false — and closes the
   * socket with 4003 — when the role is invalid, taken, or the room is full.
   */
  acceptSocket(role, socket) {
    this.resetIfExpired();
    if (role !== "host" && role !== "viewer") {
      socket.close(CLOSE_ROOM_CONFLICT, "invalid role");
      return false;
    }
    if (this.participants.has(role) || this.participants.size >= MAX_PARTICIPANTS) {
      socket.close(CLOSE_ROOM_CONFLICT, "room conflict");
      return false;
    }
    if (typeof socket.accept === "function") socket.accept();
    socket.addEventListener("message", (event) => this.onMessage(role, socket, event.data));
    socket.addEventListener("close", (event) => this.onClose(role, socket, event.code));
    socket.addEventListener("error", () => this.onClose(role, socket, 1006));
    this.participants.set(role, { socket, joinedAt: this.now() });
    this.touch();
    return true;
  }

  onMessage(role, socket, data) {
    if (this.resetIfExpired()) return;
    const entry = this.participants.get(role);
    if (!entry || entry.socket !== socket) return; // stale socket

    if (byteLength(data) > MAX_MESSAGE_BYTES) {
      socket.close(CLOSE_TOO_LARGE, "message exceeds 16 KB");
      return;
    }
    let message;
    try {
      message = JSON.parse(typeof data === "string" ? data : new TextDecoder().decode(data));
    } catch {
      socket.close(CLOSE_UNSUPPORTED_DATA, "invalid JSON");
      return;
    }
    if (!message || typeof message !== "object" || !ALLOWED_TYPES.has(message.type)) {
      socket.close(CLOSE_UNSUPPORTED_DATA, "invalid message type");
      return;
    }

    this.touch(); // sliding idle TTL — valid signaling keeps the room alive
    const otherRole = role === "host" ? "viewer" : "host";
    const peer = this.participants.get(otherRole)?.socket;
    if (isOpen(peer)) {
      peer.send(data); // forward verbatim — payload stays end-to-end encrypted
    }
  }

  onClose(role, socket, _code) {
    const entry = this.participants.get(role);
    if (entry && entry.socket === socket) {
      this.participants.delete(role);
    }
  }

  touch() {
    this.expiresAt = this.now() + ROOM_TTL_MS;
  }

  /** Closes and clears the room when the idle TTL has elapsed. */
  resetIfExpired() {
    if (this.expiresAt === 0 || this.now() < this.expiresAt) return false;
    for (const { socket } of [...this.participants.values()]) {
      if (isOpen(socket)) {
        try {
          socket.close(CLOSE_NORMAL, "room expired");
        } catch {
          /* already closed */
        }
      }
    }
    this.participants.clear();
    this.expiresAt = 0;
    return true;
  }
}
