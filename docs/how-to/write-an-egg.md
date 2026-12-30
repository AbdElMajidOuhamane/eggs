---
title: Write an Egg
description: Implement HTTP handlers, private SQLite persistence, WebSockets, and hibernation hooks in an Egg module.
type: how-to
audience: competent users
---

# Write an Egg

This guide shows how to write an Egg module that handles HTTP requests, persists state in its private SQLite database, serves WebSockets, and cleans up before hibernation. For exact signatures and field tables, see the [Egg Runtime API reference](../reference/egg-runtime-api.md).

**Prerequisites:** a running `eggs` binary and `ff` on `PATH`. See [Getting Started](../tutorials/getting-started.md).

## 1. Export `fetch(req, ctx)`

An Egg is a Fairyfly ESM module (`.js` or `.ts`, as supported by your `ff` binary) loaded by the embedded `runtime/egg_boot.js` bootstrapper (materialized to `<data_dir>/.runtime/`) inside an isolated `ff` process. `eggs` forwards each request with its path+query in `req.url` and the request body in `req.body`; `req.text()` and `req.json()` are helper methods on top of that body.

```js
export default {
  async fetch(req, ctx) {
    return Response.json({ id: ctx.id });
  },
};
```

A `fetch(req, ctx)` function is required on the default export object or directly on the module namespace. If it is missing, the bootstrapper logs an error, closes the database, and exits `1`.

Run it with:

```sh
eggs --entry app.js --port 8787
```

**Success check:** `curl -s http://127.0.0.1:8787/eggs/alpha/` returns `{"id":"alpha"}`.

## 2. Persist State with `ctx.db`

`runtime/egg_boot.js` opens `<egg_dir>/egg.db` and configures WAL mode at boot. Use the synchronous `Database` API on `ctx.db`:

```js
ctx.db.execNoArgs(`CREATE TABLE IF NOT EXISTS items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL
)`);

ctx.db.exec("INSERT INTO items (name) VALUES (?)", [name]);
const one = ctx.db.row("SELECT COUNT(*) AS total FROM items");
const all = ctx.db.rows("SELECT id, name FROM items ORDER BY id ASC");
```

A typical module initializes its schema lazily:

```js
let schemaReady = false;

function initSchema(db) {
  if (schemaReady) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS items (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT NOT NULL
    )
  `);
  schemaReady = true;
}

export default {
  async fetch(req, ctx) {
    initSchema(ctx.db);

    if (req.method === "POST") {
      const { name } = req.json() ?? {};
      ctx.db.exec("INSERT INTO items (name) VALUES (?)", [name ?? "untitled"]);
      return Response.json({ ok: true }, { status: 201 });
    }

    const rows = ctx.db.rows("SELECT id, name FROM items ORDER BY id ASC");
    return Response.json({ id: ctx.id, items: rows });
  },
};
```

Each Egg process has its own module state and its own `egg.db`. Module-level variables such as `schemaReady` reset when the process hibernates and re-hatches; the database file persists. (In `--isolation=pool`, a worker process is shared by multiple Eggs: each Egg gets its own `ctx`/`Database`, but module-level variables are shared by Eggs handled by that worker.)

For non-SQLite files, `ctx.dir` exposes the Egg's private directory (`<egg_dir>`) as an absolute path. It is writable under the default sandbox (`--allow-write=<egg_dir>`) and is used by the `kv` and `queues` examples for stores like `${ctx.dir}/store.kv` and `${ctx.dir}/queue.db`.

For online snapshots, `ctx.backup()` runs `PRAGMA wal_checkpoint(PASSIVE)` and returns `true` (or `false` if no database is open), and `ctx.serialize()` checkpoints and returns the bytes of `<egg_dir>/egg.db` (or `null` if unavailable).

`ctx.db` uses Fairyfly's synchronous API: `execNoArgs(sql)`, `exec(sql, params)`, `row(sql, params?)` (first row or null/undefined), and `rows(sql, params?)` (array of rows). Do not use parameters with `execNoArgs`.

> **Do not call `ctx.db.close()`** inside `fetch`, `onAlarm`, or WebSocket handlers. The bootstrapper owns the database lifetime and closes it during hibernation or pool context eviction.

## 3. Handle WebSockets

Export `websocket` as either a static handler object or a factory `(ctx) => ({ open, message, close })`:

```js
const peers = new Set();

export default {
  websocket: (ctx) => ({
    open(ws) {
      peers.add(ws);
    },
    message(ws, data) {
      for (const peer of peers) {
        peer.send(`[${ctx.id}] ${data}`);
      }
    },
    close(ws) {
      peers.delete(ws);
    },
  }),

  async fetch(req, ctx) {
    return Response.json({ id: ctx.id, connected: peers.size });
  },
};
```

`eggs` preserves the `Connection` and `Upgrade` headers and switches to a bidirectional raw TCP tunnel after writing the upstream request, so the WebSocket handshake and frames pass through untouched. (Pool mode's `runtime/egg_pool_worker.js` does not currently wire `mod.websocket`.)

An open WebSocket (or SSE stream) counts as `in_flight`, so a warm Egg with active connections will not idle-hibernate or complete a rolling deploy reload until those connections close. With `--ws-hibernate-ms > 0`, the daemon instead parks idle WebSocket/SSE connections, answers WebSocket pings locally, sends SSE keepalive comments, releases the Egg's `in_flight` reference so it can hibernate, and wakes/reconnects when a data frame arrives (see [API & CLI Reference](../reference/api-and-cli.md#cli-flags-eggs)).

**Success check:** connect with `ff` using the snippet in [Getting Started](../tutorials/getting-started.md#3-run-multi-app-mode-http--websockets--alarms) and see messages delivered to peers.

## 4. Stream Responses and Server-Sent Events

Return a standard `Response` whose body is a `ReadableStream` to stream chunks. For SSE, set `Content-Type: text/event-stream` and produce SSE frames (`id:`, `event:`, `data:` followed by a blank line):

```js
export default {
  async fetch(req) {
    if (new URL(req.url, "http://egg.local").pathname === "/events") {
      let n = 0;
      const stream = new ReadableStream({
        pull(controller) {
          if (n >= 5) return controller.close();
          controller.enqueue(`data: tick ${++n}\n\n`);
        },
      });
      return new Response(stream, {
        headers: {
          "content-type": "text/event-stream; charset=utf-8",
          "cache-control": "no-cache",
        },
      });
    }
    return Response.json({ ok: true });
  },
};
```

`eggs` streams responses of any size through fixed 64 KB buffers; SSE responses are detected from `Content-Type` and are never placed in the upstream keep-alive pool. See `examples/sse` for live publish/subscribe with `Last-Event-ID` replay, and `examples/body` for `ReadableStream`/`Blob` request handling.

## 5. Handle Alarms with `onAlarm`

Schedule a wake-up with `ctx.setAlarm(delayMs)` and handle it in `onAlarm(ctx)`:

```js
export default {
  async fetch(req, ctx) {
    if (req.method === "POST" && req.url === "/remind") {
      return Response.json({ fireAt: ctx.setAlarm(10_000) });
    }
    return new Response("ok");
  },
  async onAlarm(ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS events (kind TEXT, ts INTEGER)");
    ctx.db.exec("INSERT INTO events (kind, ts) VALUES (?, ?)", ["alarm", Date.now()]);
  },
};
```

Alarms survive hibernation because `ctx.setAlarm` writes `<egg_dir>/alarm.txt`; the daemon's 100 ms sweep fires it and wakes a cold Egg. See [Schedule and Handle Alarms](schedule-alarms.md).

## 6. Handle Hibernation with `onHibernate`

Optionally export `onHibernate(ctx)` to run cleanup right before checkpoint and exit:

```js
export default {
  async fetch(req, ctx) {
    return new Response("ok");
  },

  async onHibernate(ctx) {
    // Keep this fast and non-throwing.
  },
};
```

On hibernation the bootstrapper calls `onHibernate`, runs `PRAGMA wal_checkpoint(TRUNCATE)`, closes the database, and exits `0` (pool mode closes the per-Egg context without exiting the worker). If `onHibernate` throws, the remaining checkpoint/close steps are skipped and the error is logged — keep the hook non-throwing and never close the database yourself. See [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md#hibernation-sequence) for the exact sequence.

## Related

- [Egg Runtime API](../reference/egg-runtime-api.md) — `req`, `ctx`, module contract, and database details.
- [Schedule Alarms](schedule-alarms.md) — durable wake-ups from JS and the control API.
- [Configure Permissions and Sandboxing](configure-permissions.md) — network access, control routes, quotas, peer allowlisting, and kernel guardrails.
- [How `eggs` Works](../explanation/how-eggs-works.md) — isolation and lifecycle model.
- [Examples](../../examples/README.md) — runnable HTTP, SQLite, WebSocket, SSE, alarm, and AI-agent Eggs.
