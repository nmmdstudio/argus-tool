import test from "node:test";
import assert from "node:assert/strict";
import { StatelessRelay } from "../workers/pro-relay/src/relay.mjs";
import worker, {
  verifyProToken,
  constantTimeEqual,
} from "../workers/pro-relay/src/index.mjs";
import { FakeSocket, makeFakeState, makeFakeNamespace } from "./helpers.mjs";

const TOKEN = "pro-test-token-123";
const SESSION_URL = "https://relay.example.com/v1/relay/session42/ws";

function authedRequest(url, token = TOKEN, headers = {}) {
  return new Request(url, {
    headers: {
      Authorization: `Bearer ${token}`,
      Upgrade: "websocket",
      ...headers,
    },
  });
}

// ---------------------------------------------------------------------------
// Pro token gate
// ---------------------------------------------------------------------------

test("verifyProToken accepts only the exact configured bearer token", () => {
  const env = { PRO_RELAY_TOKEN: TOKEN };
  assert.equal(verifyProToken(authedRequest(SESSION_URL), env), true);
  assert.equal(verifyProToken(authedRequest(SESSION_URL, "wrong"), env), false);
  assert.equal(verifyProToken(authedRequest(SESSION_URL, ""), env), false);

  const noHeader = new Request(SESSION_URL, { headers: { Upgrade: "websocket" } });
  assert.equal(verifyProToken(noHeader, env), false, "missing Authorization");

  const basic = new Request(SESSION_URL, {
    headers: { Authorization: `Basic ${TOKEN}`, Upgrade: "websocket" },
  });
  assert.equal(verifyProToken(basic, env), false, "wrong scheme");

  assert.equal(verifyProToken(authedRequest(SESSION_URL), {}), false, "unconfigured fails closed");
  assert.equal(
    verifyProToken(authedRequest(SESSION_URL), { PRO_RELAY_TOKEN: "" }),
    false,
    "empty configured token fails closed",
  );
});

test("constantTimeEqual compares correctly across lengths and types", () => {
  assert.equal(constantTimeEqual("abc", "abc"), true);
  assert.equal(constantTimeEqual("abc", "abd"), false);
  assert.equal(constantTimeEqual("abc", "abcd"), false);
  assert.equal(constantTimeEqual("", ""), true);
  assert.equal(constantTimeEqual(null, "x"), false);
});

test("router rejects missing/invalid Pro bearer tokens with 401", async () => {
  const ns = makeFakeNamespace();
  const env = { STATELESS_RELAY: ns, PRO_RELAY_TOKEN: TOKEN };

  let res = await worker.fetch(
    new Request(`${SESSION_URL}?role=host`, { headers: { Upgrade: "websocket" } }),
    env,
  );
  assert.equal(res.status, 401, "missing token");

  res = await worker.fetch(authedRequest(`${SESSION_URL}?role=host`, "wrong-token"), env);
  assert.equal(res.status, 401, "wrong token");

  assert.deepEqual(ns.calls.idFromName, [], "unauthorized requests never reach the DO");
});

test("router validates session id, role, and upgrade, then dispatches", async () => {
  const ns = makeFakeNamespace();
  const env = { STATELESS_RELAY: ns, PRO_RELAY_TOKEN: TOKEN };

  let res = await worker.fetch(authedRequest("https://relay.example.com/v1/nope?role=host"), env);
  assert.equal(res.status, 404, "unknown route");

  res = await worker.fetch(authedRequest("https://relay.example.com/v1/relay/short/ws?role=host"), env);
  assert.equal(res.status, 400, "session id too short");

  res = await worker.fetch(authedRequest("https://relay.example.com/v1/relay/abcd!234/ws?role=host"), env);
  assert.equal(res.status, 400, "session id with invalid characters");

  res = await worker.fetch(authedRequest(SESSION_URL), env);
  assert.equal(res.status, 400, "missing role");

  res = await worker.fetch(authedRequest(`${SESSION_URL}?role=admin`), env);
  assert.equal(res.status, 400, "invalid role");

  res = await worker.fetch(
    new Request(`${SESSION_URL}?role=host`, {
      headers: { Authorization: `Bearer ${TOKEN}` },
    }),
    env,
  );
  assert.equal(res.status, 426, "missing WebSocket upgrade");

  res = await worker.fetch(authedRequest(`${SESSION_URL}?role=viewer`), env);
  assert.equal(res.status, 200, "stub response passthrough");
  assert.deepEqual(ns.calls.idFromName, ["session42"]);
  assert.deepEqual(ns.calls.get, ["session42"]);
});

// ---------------------------------------------------------------------------
// Relay behavior
// ---------------------------------------------------------------------------

test("valid host+viewer exchange opaque payloads in both directions", () => {
  const state = makeFakeState();
  const relay = new StatelessRelay(state, {});
  const host = new FakeSocket();
  const viewer = new FakeSocket();

  assert.equal(relay.acceptSocket("host", host), true);
  assert.equal(relay.acceptSocket("viewer", viewer), true);

  // host → viewer (text).
  host.receive("encrypted-text-packet");
  assert.deepEqual(viewer.sent, ["encrypted-text-packet"]);
  assert.deepEqual(host.sent, [], "never echoes back to the sender");

  // viewer → host (binary, opaque — relay must not inspect it).
  const binary = new Uint8Array([1, 2, 3, 255, 0, 128]).buffer;
  viewer.receive(binary);
  assert.deepEqual(host.sent, [binary]);
  assert.deepEqual(viewer.sent, ["encrypted-text-packet"]);

  assert.deepEqual(state.storageCalls, [], "zero storage calls");
});

test("frames are dropped (not forwarded) while a peer is missing", () => {
  const relay = new StatelessRelay(makeFakeState(), {});
  const host = new FakeSocket();
  relay.acceptSocket("host", host);

  host.receive("packet-with-no-viewer");
  assert.deepEqual(host.sent, []);
  assert.deepEqual(host.closeCalls, [], "lone sender is not closed");
});

test("viewer disconnect immediately closes the host socket and clears state", () => {
  const state = makeFakeState();
  const relay = new StatelessRelay(state, {});
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  relay.acceptSocket("host", host);
  relay.acceptSocket("viewer", viewer);

  viewer.close(1000, "viewer gone");

  assert.equal(host.closeCalls.length, 1, "relay must close the host socket");
  assert.equal(host.closeCalls[0].code, 1000);
  assert.equal(relay.host, null, "host reference cleared");
  assert.equal(relay.viewer, null, "viewer reference cleared");

  // The relay is reusable after teardown.
  const host2 = new FakeSocket();
  const viewer2 = new FakeSocket();
  assert.equal(relay.acceptSocket("host", host2), true);
  assert.equal(relay.acceptSocket("viewer", viewer2), true);
  host2.receive("after-teardown");
  assert.deepEqual(viewer2.sent, ["after-teardown"]);

  assert.deepEqual(state.storageCalls, [], "zero storage calls");
});

test("host disconnect tears down the viewer symmetrically", () => {
  const relay = new StatelessRelay(makeFakeState(), {});
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  relay.acceptSocket("host", host);
  relay.acceptSocket("viewer", viewer);

  host.close(1000, "host gone");
  assert.equal(viewer.closeCalls.length, 1);
  assert.equal(relay.host, null);
  assert.equal(relay.viewer, null);
});

test("frames over 64 KB are rejected with 1009 and never forwarded", () => {
  const relay = new StatelessRelay(makeFakeState(), {});
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  relay.acceptSocket("host", host);
  relay.acceptSocket("viewer", viewer);

  const exact = "x".repeat(64 * 1024);
  host.receive(exact);
  assert.deepEqual(viewer.sent, [exact], "exactly 64 KB is allowed");

  host.receive("x".repeat(64 * 1024 + 1));
  assert.equal(host.closeCalls.at(-1).code, 1009, "64 KB + 1 byte is rejected");
  assert.deepEqual(viewer.sent, [exact], "oversized frame must not be forwarded");

  // Binary frames are measured too.
  const host2 = new FakeSocket();
  const viewer2 = new FakeSocket();
  const relay2 = new StatelessRelay(makeFakeState(), {});
  relay2.acceptSocket("host", host2);
  relay2.acceptSocket("viewer", viewer2);
  host2.receive(new Uint8Array(64 * 1024 + 1).buffer);
  assert.equal(host2.closeCalls.at(-1).code, 1009);
  assert.deepEqual(viewer2.sent, []);
});

test("duplicate role is rejected with close code 4003 / HTTP 409", async () => {
  const relay = new StatelessRelay(makeFakeState(), {});
  const host = new FakeSocket();
  assert.equal(relay.acceptSocket("host", host), true);

  const dup = new FakeSocket();
  assert.equal(relay.acceptSocket("host", dup), false);
  assert.equal(dup.closeCalls[0].code, 4003);

  const res = await relay.fetch(authedRequest(`${SESSION_URL}?role=host`));
  assert.equal(res.status, 409, "duplicate role via fetch");
});

test("stateless relay never touches durable storage across its full lifecycle", () => {
  const state = makeFakeState();
  const relay = new StatelessRelay(state, {});
  const host = new FakeSocket();
  const viewer = new FakeSocket();
  relay.acceptSocket("host", host);
  relay.acceptSocket("viewer", viewer);
  host.receive("packet-1");
  viewer.receive(new Uint8Array([9, 9, 9]).buffer);
  host.receive("x".repeat(70 * 1024)); // oversized → close → teardown
  viewer.close(1000, "bye");
  assert.deepEqual(state.storageCalls, [], "state.storage must never be used");
});
