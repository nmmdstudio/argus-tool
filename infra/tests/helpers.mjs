// Shared test doubles for the infra worker suites. Plain ESM, zero deps.
// This file is imported by the *.test.mjs suites; it is not a test file itself.

export const WS_OPEN = 1;
export const WS_CLOSED = 3;

/**
 * Fake server-side WebSocket with the same surface the workers use:
 * accept(), addEventListener(), send(), close(), readyState.
 * close() emits a "close" event synchronously, mirroring the real runtime.
 */
export class FakeSocket {
  constructor() {
    this.readyState = WS_OPEN;
    this.sent = [];
    this.closeCalls = [];
    this.accepted = false;
    this.listeners = new Map();
  }

  accept() {
    this.accepted = true;
  }

  addEventListener(type, listener) {
    const list = this.listeners.get(type) ?? [];
    list.push(listener);
    this.listeners.set(type, list);
  }

  send(data) {
    if (this.readyState !== WS_OPEN) {
      throw new Error("send() on a closed socket — worker failed to guard isOpen");
    }
    this.sent.push(data);
  }

  close(code = 1000, reason = "") {
    if (this.readyState === WS_CLOSED) return;
    this.closeCalls.push({ code, reason });
    this.readyState = WS_CLOSED;
    this.emit("close", { code, reason, wasClean: true });
  }

  emit(type, event) {
    for (const listener of this.listeners.get(type) ?? []) {
      listener(event);
    }
  }

  /** Test helper: simulate an inbound frame from the remote peer. */
  receive(data) {
    this.emit("message", { data });
  }
}

/**
 * Fake Durable Object state whose `storage` is a self-returning spy proxy:
 * ANY property access or call is recorded (and returns the proxy again, so
 * chained calls like storage.get(...).then don't crash the worker under test).
 * Tests assert `storageCalls` is empty to prove zero storage usage.
 */
export function makeFakeState() {
  const storageCalls = [];
  const storage = new Proxy(function () {}, {
    get(_target, prop) {
      storageCalls.push(`get:${String(prop)}`);
      return storage;
    },
    apply(_target, _thisArg, args) {
      storageCalls.push(`call:${args.map(String).join(",")}`);
      return storage;
    },
  });
  return { storageCalls, storage, id: "fake-do-id" };
}

/** Fake Durable Object namespace: records idFromName/get and returns a stub. */
export function makeFakeNamespace() {
  const calls = { idFromName: [], get: [] };
  return {
    calls,
    idFromName(name) {
      calls.idFromName.push(name);
      return { name };
    },
    get(id) {
      calls.get.push(id.name);
      return {
        async fetch(_request) {
          return new Response("stub-ferry", { status: 200 });
        },
      };
    },
  };
}

/**
 * Fake D1 database. Records every prepare/bind/run/all; `setResults(rows)`
 * configures what `.all()` returns.
 */
export function makeFakeD1({ results = [] } = {}) {
  const calls = { prepare: [], bind: [], run: 0, all: 0 };
  const state = { results };
  return {
    calls,
    setResults(rows) {
      state.results = rows;
    },
    prepare(sql) {
      calls.prepare.push(sql);
      const run = async () => {
        calls.run += 1;
        return { success: true, meta: { changes: 1 } };
      };
      const all = async () => {
        calls.all += 1;
        return { results: state.results };
      };
      return {
        sql,
        bind(...args) {
          calls.bind.push(args);
          return { run, all };
        },
        run,
        all,
      };
    },
  };
}
