# Writing Eggs

An Egg is a standard Fairyfly ESM module (`.js` or `.ts`) whose default export implements `fetch(req, ctx)` and optional lifecycle hooks (`websocket`, `onAlarm`, `onHibernate`).

## Module Contract

```js
export default {
  // Required: handle HTTP requests routed to this Egg
  async fetch(req, ctx) {
    return Response.json({ id: ctx.id });
  },

  // Optional: WebSocket handlers (object or (ctx) => handlers)
  websocket: (ctx) => ({
    open(ws) {},
    message(ws, data) {},
    close(ws, code, reason) {},
  }),

  // Optional: invoked when a scheduled alarm fires
  async onAlarm(ctx) {},

  // Optional: invoked right before WAL checkpoint & exit
  async onHibernate(ctx) {},
};
```

## The `req` Object

`runtime/egg_boot.js` passes a lightweight request object to `fetch(req, ctx)`:

| Property / Method | Type | Description |
|---|---|---|
| `req.url` | `string` | Forwarded path + query string (e.g. `"/inc?step=1"` or `"/"`) |
| `req.method` | `string` | HTTP method (`"GET"`, `"POST"`, etc.) |
| `req.headers` | `Headers` / `object` | Incoming request headers (includes `X-Egg-Id`) |
| `req.body` | `string \| undefined` | Raw request body |
| `req.text()` | `() => string` | Returns body as string (`""` if empty) |
| `req.json()` | `() => any` | Parses body as JSON (`null` if empty) |

Return a standard Fairyfly `Response` (e.g. `new Response(...)` or `Response.json(...)`).

## The `ctx` Object

| Property / Method | Description |
|---|---|
| `ctx.id` | Unique Egg ID (`[a-zA-Z0-9_-]`, 1..64 chars) |
| `ctx.db` | Pre-opened Fairyfly `Database` handle for `<egg_dir>/egg.db` (WAL mode) |
| `ctx.setAlarm(delayMs)` | Schedules `onAlarm(ctx)` after `delayMs`; returns `fireAtMs` (epoch ms) |
| `ctx.cancelAlarm()` | Cancels any pending alarm for this Egg |

> **Do not call `ctx.db.close()`** inside `fetch` or `onAlarm`. `egg_boot.js` keeps `ctx.db` open while the Egg is warm and runs `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()` automatically during hibernation.

## Using SQLite (`ctx.db`)

Fairyfly's `Database` API is synchronous and fast:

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

## Using WebSockets

Export `websocket` as either a static handler object or a factory `(ctx) => ({ open, message, close })` so your WebSocket handlers have access to `ctx.id`, `ctx.db`, and `ctx.setAlarm`:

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

Note that `eggs` keeps `in_flight > 0` while a WebSocket is open, so an Egg with active WebSocket clients will not idle-hibernate until all clients disconnect.

## Using Durable Alarms

Alarms survive hibernation. If you call `ctx.setAlarm(60_000)` and the Egg hibernates after 5 seconds of idle time, `eggs` will automatically re-hatch the Egg at 60 seconds and invoke `onAlarm(ctx)`:

```js
export default {
  async fetch(req, ctx) {
    if (req.method === "POST" && req.url === "/remind") {
      const fireAt = ctx.setAlarm(10_000);
      return Response.json({ scheduled_for: fireAt });
    }
    return new Response("ok");
  },

  async onAlarm(ctx) {
    ctx.db.exec("INSERT INTO events (kind, ts) VALUES (?, ?)", ["alarm", Date.now()]);
  },
};
```

## Outbound Network & Permissions

By default, Eggs can only bind their own loopback port (`127.0.0.1:<port>`). If your Egg needs to call external APIs via `fetch(...)`, pass `--allow-net=<hosts>` (and optionally `--deny-private-net`) when starting `eggs`:

```sh
./zig-out/bin/eggs --entry my_egg.js --allow-net=api.example.com:443 --deny-private-net
```
