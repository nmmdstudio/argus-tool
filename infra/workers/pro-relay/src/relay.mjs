// StatelessRelay Durable Object — Tier 3 pro relay
// (shared/specs/sync-protocol-v1.md §1, Tier 3 row).
//
// Stateless guarantee: this class makes ZERO calls to state.storage.
// Packets are opaque (end-to-end encrypted host<->viewer); the relay checks
// only the frame-size envelope and forwards verbatim while BOTH sockets are
// open. On viewer disconnect the host socket is closed immediately and all
// in-memory references are cleared ("active only while a viewer is open").
// Host disconnect tears down the viewer symmetrically — a half-open relay
// serves no purpose.
//
// Plain class (no `cloudflare:workers` import) so the same file runs in
// production and under `node --test` (see infra/tests/).

const MAX_FRAME_BYTES = 64 * 1024;

const WS_OPEN = 1;
const CLOSE_NORMAL = 1000; // peer disconnected / normal teardown
const CLOSE_TOO_LARGE = 1009; // frame over 64 KB
const CLOSE_ROOM_CONFLICT = 4003; // duplicate role (app-specific)

function byteLength(data) {
  if (typeof data === "string") return new TextEncoder().encode(data).length;
  if (data instanceof ArrayBuffer) return data.byteLength;
  if (ArrayBuffer.isView(data)) return data.byteLength;
  return 0;
}

function isOpen(socket) {
  return Boolean(socket) && socket.readyState === WS_OPEN;
}

export class StatelessRelay {
  constructor(state, env) {
    this.state = state;
    this.env = env;
    this.host = null;
    this.viewer = null;
  }

  async fetch(request) {
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("Expected a WebSocket upgrade", { status: 426 });
    }
    const role = new URL(request.url).searchParams.get("role");
    if (role !== "host" && role !== "viewer") {
      return new Response("role must be host or viewer", { status: 400 });
    }
    if (this.slotFor(role) !== null) {
      return new Response("Role already connected", { status: 409 });
    }
    // Runtime-only path: WebSocketPair exists on Cloudflare, not in Node.
    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    this.acceptSocket(role, server);
    return new Response(null, { status: 101, webSocket: client });
  }

  slotFor(role) {
    if (role === "host") return this.host;
    if (role === "viewer") return this.viewer;
    return undefined;
  }

  /**
   * Registers a server-side socket for a role. Returns false — and closes the
   * socket with 4003 — when the role is invalid or already connected.
   */
  acceptSocket(role, socket) {
    if (role !== "host" && role !== "viewer") {
      socket.close(CLOSE_ROOM_CONFLICT, "invalid role");
      return false;
    }
    if (this.slotFor(role) !== null) {
      socket.close(CLOSE_ROOM_CONFLICT, "role already connected");
      return false;
    }
    if (typeof socket.accept === "function") socket.accept();
    socket.addEventListener("message", (event) => this.onMessage(role, socket, event.data));
    socket.addEventListener("close", (event) => this.onClose(role, socket, event.code));
    socket.addEventListener("error", () => this.onClose(role, socket, 1006));
    if (role === "host") this.host = socket;
    else this.viewer = socket;
    return true;
  }

  onMessage(role, socket, data) {
    if (this.slotFor(role) !== socket) return; // stale socket
    if (byteLength(data) > MAX_FRAME_BYTES) {
      socket.close(CLOSE_TOO_LARGE, "frame exceeds 64 KB");
      return;
    }
    // Forward strictly while BOTH sockets are open; otherwise drop silently.
    if (!isOpen(this.host) || !isOpen(this.viewer)) return;
    const peer = role === "host" ? this.viewer : this.host;
    if (isOpen(peer)) {
      peer.send(data); // opaque payload — never inspected, never stored
    }
  }

  onClose(role, socket, _code) {
    if (this.slotFor(role) !== socket) return; // stale socket
    const peer = role === "host" ? this.viewer : this.host;
    // Clear in-memory references FIRST so re-entrant close events are no-ops.
    this.host = null;
    this.viewer = null;
    if (isOpen(peer)) {
      try {
        peer.close(CLOSE_NORMAL, "peer disconnected");
      } catch {
        /* already closed */
      }
    }
  }
}
