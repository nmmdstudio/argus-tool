import test from "node:test";
import assert from "node:assert/strict";
import { SignalingRoom } from "../workers/webrtc-signaling/src/room.mjs";
import worker from "../workers/webrtc-signaling/src/index.mjs";
import { FakeSocket, makeFakeState, makeFakeNamespace } from "./helpers.mjs";

const ROOM_URL = "https://sig.example.com/v1/rooms/room1234/ws";

function makeRoom() {
  const state = makeFakeState();
  let nowMs = 1_000_000;
  const room = new SignalingRoom(state, {}, () => nowMs);
  return {
    room,
    state,
    advance(ms) {
      nowMs += ms;
    },
  };
}

function upgradeRequest(url) {
  return new Request(url, { headers: { Upgrade: "websocket" } });
}

// ---------------------------------------------------------------------------
// Relay behavior
// ---------------------------------------------------------------------------

test("host+viewer join and offer/answer/ice_candidate/ping relay only to the opposite peer", () => {
  const { room, state } = makeRoom();
  const host = new FakeSocket();
  const viewer = new FakeSocket();

  assert.equal(room.acceptSocket("host", host), true);
  assert.equal(room.acceptSocket("viewer", viewer), true);
  assert.ok(host.accepted && viewer.accepted, "sockets must be accepted");

  const offer = JSON.stringify({ type: "offer", sdp: "v=0,o=- 1 1 IN IP4 127.0.0.1" });
  host.receive(offer);
  assert.deepEqual(viewer.sent, [offer], "offer goes to the viewer");
  assert.deepEqual(host.sent, [], "offer never echoes back to the host");

  const answer = JSON.stringify({ type: "answer", sdp: "v=0,o=- 2 2 IN IP4 127.0.0.1" });
  viewer.receive(answer);
  assert.deepEqual(host.sent, [answer], "answer goes to the host");
  assert.deepEqual(viewer.sent, [offer], "answer never echoes back to the viewer");

  const ice = JSON.stringify({ type: "ice_candidate", candidate: "candidate:1 1 udp 2130706431 192.168.1.5 5000 typ host" });
  host.receive(ice);
  assert.deepEqual(viewer.sent, [offer, ice]);

  const ping = JSON.stringify({ type: "ping" });
  viewer.receive(ping);
  assert.deepEqual(host.sent, [answer, ping], "ping is a valid relayed type");

  assert.deepEqual(state.storageCalls, [], "zero storage calls");
});

test("duplicate role and third participant are rejected (4003 socket / 409 HTTP)", async () => {
  const { room } = makeRoom();
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  room.acceptSocket("host", host);
  room.acceptSocket("viewer", viewer);

  // Socket-level guard: close code 4003.
  const dupHost = new FakeSocket();
  assert.equal(room.acceptSocket("host", dupHost), false);
  assert.equal(dupHost.closeCalls.length, 1);
  assert.equal(dupHost.closeCalls[0].code, 4003);

  const dupViewer = new FakeSocket();
  assert.equal(room.acceptSocket("viewer", dupViewer), false);
  assert.equal(dupViewer.closeCalls[0].code, 4003);

  // HTTP-level guard: 409 before any upgrade happens.
  let res = await room.fetch(upgradeRequest(`${ROOM_URL}?role=host`));
  assert.equal(res.status, 409, "duplicate host via fetch");
  res = await room.fetch(upgradeRequest(`${ROOM_URL}?role=viewer`));
  assert.equal(res.status, 409, "duplicate viewer via fetch (room full)");
});

test("invalid frame type, malformed JSON, and oversized messages are rejected", () => {
  const { room, state } = makeRoom();
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  room.acceptSocket("host", host);
  room.acceptSocket("viewer", viewer);

  // Unknown type → 1003, nothing forwarded.
  host.receive(JSON.stringify({ type: "evil" }));
  assert.equal(host.closeCalls.at(-1).code, 1003);
  assert.deepEqual(viewer.sent, []);

  // Malformed JSON → 1003.
  const host2 = new FakeSocket();
  const viewer2 = new FakeSocket();
  const room2 = new SignalingRoom(makeFakeState(), {});
  room2.acceptSocket("host", host2);
  room2.acceptSocket("viewer", viewer2);
  host2.receive("{not json");
  assert.equal(host2.closeCalls.at(-1).code, 1003);
  assert.deepEqual(viewer2.sent, []);

  // Non-object JSON → 1003.
  const host3 = new FakeSocket();
  const viewer3 = new FakeSocket();
  const room3 = new SignalingRoom(makeFakeState(), {});
  room3.acceptSocket("host", host3);
  room3.acceptSocket("viewer", viewer3);
  host3.receive('"just a string"');
  assert.equal(host3.closeCalls.at(-1).code, 1003);

  // Oversized (> 16 KB) → 1009, nothing forwarded.
  const host4 = new FakeSocket();
  const viewer4 = new FakeSocket();
  const room4 = new SignalingRoom(makeFakeState(), {});
  room4.acceptSocket("host", host4);
  room4.acceptSocket("viewer", viewer4);
  const prefix = '{"type":"offer","sdp":"';
  const suffix = '"}';
  const exact = prefix + "x".repeat(16 * 1024 - prefix.length - suffix.length) + suffix;
  assert.equal(exact.length, 16 * 1024);
  host4.receive(exact);
  assert.deepEqual(viewer4.sent, [exact], "exactly 16 KB is allowed");
  host4.receive(exact + "x");
  assert.equal(host4.closeCalls.at(-1).code, 1009, "16 KB + 1 byte is rejected");
  assert.deepEqual(viewer4.sent, [exact], "oversized frame must not be forwarded");

  assert.deepEqual(state.storageCalls, [], "zero storage calls");
});

test("room expires after 5 minutes idle and accepts new participants afterwards", () => {
  const { room, advance } = makeRoom();
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  room.acceptSocket("host", host);
  room.acceptSocket("viewer", viewer);

  // Valid activity at T+4min refreshes the sliding TTL (now valid until T+9min).
  advance(4 * 60 * 1000);
  host.receive(JSON.stringify({ type: "ping" }));
  assert.equal(viewer.sent.length, 1, "room still alive at T+4min");

  // Idle past the refreshed TTL → next frame expires the room.
  advance(6 * 60 * 1000); // T+10min
  host.receive(JSON.stringify({ type: "ping" }));
  assert.equal(host.closeCalls.at(-1).code, 1000, "host closed on expiry");
  assert.equal(viewer.closeCalls.at(-1).code, 1000, "viewer closed on expiry");
  assert.equal(viewer.sent.length, 1, "expired room must not forward");

  // The room is reusable after expiry.
  const host2 = new FakeSocket();
  assert.equal(room.acceptSocket("host", host2), true);
});

test("a valid message with no peer present is dropped silently", () => {
  const { room } = makeRoom();
  const host = new FakeSocket();
  room.acceptSocket("host", host);
  host.receive(JSON.stringify({ type: "offer", sdp: "x" }));
  assert.deepEqual(host.sent, []);
  assert.deepEqual(host.closeCalls, [], "no peer must not close the sender");
});

test("signaling room never touches durable storage across its full lifecycle", async () => {
  const { room, state, advance } = makeRoom();
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  room.acceptSocket("host", host);
  room.acceptSocket("viewer", viewer);
  host.receive(JSON.stringify({ type: "offer", sdp: "x" }));
  viewer.receive(JSON.stringify({ type: "answer", sdp: "y" }));
  host.receive("garbage");
  viewer.close(1000, "done");
  advance(10 * 60 * 1000);
  await room.fetch(upgradeRequest(`${ROOM_URL}?role=host`)).catch(() => {});
  assert.deepEqual(state.storageCalls, [], "state.storage must never be used");
});

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

test("router validates route, room id, role, and upgrade before dispatch", async () => {
  const ns = makeFakeNamespace();
  const env = { SIGNALING_ROOM: ns };

  let res = await worker.fetch(new Request("https://sig.example.com/v1/nope"), env);
  assert.equal(res.status, 404, "unknown route");

  res = await worker.fetch(upgradeRequest("https://sig.example.com/v1/rooms/short/ws?role=host"), env);
  assert.equal(res.status, 400, "room id too short");

  res = await worker.fetch(upgradeRequest("https://sig.example.com/v1/rooms/abcd!234/ws?role=host"), env);
  assert.equal(res.status, 400, "room id with invalid characters");

  res = await worker.fetch(upgradeRequest(`${ROOM_URL}`), env);
  assert.equal(res.status, 400, "missing role");

  res = await worker.fetch(upgradeRequest(`${ROOM_URL}?role=admin`), env);
  assert.equal(res.status, 400, "invalid role");

  res = await worker.fetch(new Request(`${ROOM_URL}?role=host`), env);
  assert.equal(res.status, 426, "missing WebSocket upgrade");

  // Valid upgrade dispatches to the room named by the URL.
  res = await worker.fetch(upgradeRequest(`${ROOM_URL}?role=host`), env);
  assert.equal(res.status, 200, "stub response passthrough");
  assert.deepEqual(ns.calls.idFromName, ["room1234"]);
  assert.deepEqual(ns.calls.get, ["room1234"]);
});
