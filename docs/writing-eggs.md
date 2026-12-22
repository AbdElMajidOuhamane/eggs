# Writing Eggs

An Egg is a Fairyfly ESM module (`.js` or `.ts`, as supported by your `ff` binary) loaded by `runtime/egg_boot.js` inside an isolated `ff` process.

## Module Contract

The bootstrapper loads your module with:

```js
const imported = await import(eggEntry);
const mod = imported.default ?? imported;
```

A `fetch(req, ctx)` function is **required** (on the default export object or directly on the module namespace). If it is missing, the bootstrapper logs an error, closes the database, and exits `1`.

```js
export default {
  // Required: handle HTTP requests routed to this Egg
  async fetch(req, ctx) {
    return Response.json({ id: ctx.id });
  },

  // Optional: WebSocket handlers (static object or (ctx) => handlers)
  websocket: (ctx) => ({
    open(ws) {},
    message(ws, data) {},
    close(ws, code, reason) {},
  }),

  // Optional: invoked when a scheduled alarm fires
  async onAlarm(ctx) {},

  // Optional: invoked right before checkpoint & exit
  async onHibernate(ctx) {},
};
```

- If `mod.websocket` is a function, it is called once at boot with `ctx` and its return value is passed to Fairyfly's `http.serve` as `websocket`. Otherwise `mod.websocket` is passed through as-is.
- `onAlarm` and `onHibernate` are looked up as functions on `mod` when the corresponding internal endpoint is called.

## The `req` Object

`runtime/egg_boot.js` wraps the values passed by Fairyfly's `http.serve(url, method, body, headers)` callback into a lightweight request object:

| Property / Method | Description |
|---|---|
| `req.url` | URL string passed to `http.serve`: the forwarded path + query for path routes, or the original request target for `X-Egg-Id` routes |
| `req.method` | HTTP method (`"GET"`, `"POST"`, etc.) |
| `req.headers` | The `headers` value from Fairyfly's `http.serve` callback (includes forwarded headers; path routes add `X-Egg-Id`) |
| `req.body` | The `body` value from Fairyfly's `http.serve` callback |
| `req.text()` | Returns `body ?? ""` |
| `req.json()` | Returns `body ? JSON.parse(body) : null` (throws on invalid JSON in a truthy body) |

Return a standard Fairyfly `Response` (for example `new Response(...)` or `Response.json(...)`).

## The `ctx` Object

| Property / Method | Behavior |
|---|---|
| `ctx.id` | Egg ID from `EGG_ID` (`[a-zA-Z0-9_-]`, 1..64 chars for routed IDs) |
| `ctx.db` | Open Fairyfly `Database` handle created with `Database.open(EGG_DB)` for `<egg_dir>/egg.db` |
| `ctx.setAlarm(delayMs)` | Computes `Date.now() + Math.max(0, Math.floor(Number(delayMs) || 0))`, writes `<egg_dir>/alarm.txt` containing `<fireAt>\n`, and returns `fireAt` (wall-clock epoch ms) |
| `ctx.cancelAlarm()` | Deletes `<egg_dir>/alarm.txt` if it exists; returns nothing |

> **Do not call `ctx.db.close()`** inside `fetch`, `onAlarm`, or WebSocket handlers. The bootstrapper keeps the database open while the Egg is warm and closes it during hibernation.

### Hibernation and `onHibernate`

On `POST /__eggs/hibernate`, the bootstrapper:

1. Guards against duplicate hibernation with a `hibernating` flag.
2. Calls `await mod.onHibernate(ctx)` if exported.
3. Runs `PRAGMA wal_checkpoint(TRUNCATE)` and `db.close()`.
4. Schedules `process.exit(0)` after 5 ms and returns `"hibernating"`.

The hook, checkpoint, and `db.close()` are inside the same `try/catch`. If `onHibernate` throws, the error is logged (`egg_boot: hibernate error`) and the remaining checkpoint/close steps are skipped, but the process still exits `0` after 5 ms. Keep `onHibernate` non-throwing and do not close the database yourself.

### SQLite (`ctx.db`)

`runtime/egg_boot.js` opens `egg.db` and configures WAL mode immediately at boot:

```js
const db = Database.open(eggDbPath);
db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
```

The checkpoint behavior in the bootstrapper is:

- Periodic checkpoint endpoint `/__eggs/checkpoint`: `PRAGMA wal_checkpoint(PASSIVE)`.
- Hibernation: `PRAGMA wal_checkpoint(TRUNCATE)` followed by `db.close()`.

The examples use Fairyfly's synchronous `Database` API:

```js
ctx.db.execNoArgs(`CREATE TABLE IF NOT EXISTS items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL
)`);

ctx.db.exec("INSERT INTO items (name) VALUES (?)", [name]);
const one = ctx.db.row("SELECT COUNT(*) AS total FROM items");
const all = ctx.db.rows("SELECT id, name FROM items ORDER BY id ASC");
```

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

Each Egg process has its own module state and its own `egg.db`. Module-level variables such as `schemaReady` reset when the process hibernates and re-hatches; the database file persists.

## Using WebSockets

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

`eggs` does not parse WebSocket frames. It preserves the `Connection` and `Upgrade` headers, forwards the request head, and switches the connection to a bidirectional raw TCP tunnel after writing the upstream request. The handshake and frames pass through untouched.

An open WebSocket is counted in `in_flight` for the Egg, so a warm Egg with active WebSocket connections will not idle-hibernate or complete a rolling deploy reload until those connections close.

## Durable Alarms

### From JS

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

`ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt` directly from JS (single `fs.writeFile`, no temp/rename). Delays are clamped to `>= 0` and floored to an integer, and the alarm fires on the wall clock, not a monotonic timer.

### From the control API

`POST /_eggs/alarm/<id>?in_ms=<N>` (and the `/apps/<app>/...` variant) inserts/updates the alarm in the daemon's in-memory `AlarmTable` and, if that Egg currently has a resident slot with a known directory, also writes `alarm.txt` atomically via temp file + rename. Missing/invalid/negative `in_ms` is treated as `0`.

### How the daemon fires alarms

The daemon runs a 100 ms sweep timer:

1. While an Egg is `warm`, each sweep reads `<egg_dir>/alarm.txt` if present and upserts its timestamp into `AlarmTable`.
2. Due alarms (`fire_at_ms <= wall-clock now`) are popped from the table, at most **16 per sweep**.
3. `alarms_fired_total` increments as soon as an alarm is popped, even if delivery is skipped or fails.
4. Dispatch behavior:
   - **Warm**: deletes `alarm.txt`, updates `last_active_ms`, and sends `POST /__eggs/alarm` to the Egg. The bootstrapper calls `mod.onAlarm(ctx)` if present and returns `alarm_ok`; errors are logged and return `500`. The daemon does not retry and does not count alarm delivery in `in_flight`.
   - **Hatching**: marks the slot's `pending_alarm` flag. Once the loopback port is ready, it deletes `alarm.txt` and sends `POST /__eggs/alarm` (after waking any waiting HTTP connections).
   - **Hibernating**: the popped alarm is discarded.
   - **Not resident**: the daemon allocates a slot and spawns the Egg (with the same S3 lease/pull flow as a request). Once warm, it delivers `POST /__eggs/alarm`. If the slot cannot be allocated, spawning fails, or another node owns the lease, the popped alarm is dropped.
5. When an Egg process exits, the daemon also reads `alarm.txt` (if present) and upserts it into `AlarmTable` before releasing the slot.

Persistence details:

- `ctx.setAlarm` writes to disk inside the Egg directory, so it survives hibernation and is re-synced on future warm sweeps as long as the directory/file exists.
- Control-API alarms for an Egg that has **never been hatched** exist only in the daemon's in-memory table and are lost on daemon restart.
- Alarms are not replicated to S3.
- `ctx.cancelAlarm()` only deletes `alarm.txt`. The warm sweep only upserts from the file; it does not remove existing `AlarmTable` entries when the file disappears. If the sweep already observed the file, use the control API `DELETE /_eggs/alarm/<id>` (or the app variant) to cancel the in-memory entry and the file together.

## Internal Bootstrapper Endpoints

`runtime/egg_boot.js` serves these internal routes for the daemon:

| Route | Behavior |
|---|---|
| `GET /__eggs/health` | Returns `200 "ok"` |
| `POST /__eggs/checkpoint` | Runs `PRAGMA wal_checkpoint(PASSIVE)`; returns `200 checkpoint_ok` or `500 checkpoint_error` |
| `POST /__eggs/alarm` | Calls `await mod.onAlarm(ctx)` if present; returns `200 alarm_ok` or `500 alarm_error` |
| `POST /__eggs/hibernate` | Runs the hibernation sequence above; returns `200 hibernating` |

These are daemon↔bootstrapper internals. They are not authenticated by `eggs` and are served before user `fetch`, so avoid routing arbitrary client paths to `/__eggs/*` if that matters to your app.

## Outbound Network & Permissions

Each Egg process is spawned with deny-by-default Fairyfly permissions:

```text
ff <boot_abs>
  --allow-read=<egg_dir>,<entry_dir>,<boot_dir>
  --allow-write=<egg_dir>
  --allow-net=127.0.0.1:<port>[,<--allow-net scope>]
  --allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR
  --max-heap=<max_heap>
  --max-stack=<max_stack>
  --cpu-budget=<cpu_budget_ms>
  --max-log-bytes=<max_log_bytes>
  --max-connections=<max_connections>
  [--deny-private-net]
  [--simple-sandbox]   # Linux only, unless --no-sandbox
```

The child environment contains only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `FF_WATCH_PARENT=<eggs_pid>`, and `PATH` (if present on the daemon). `stdin` is ignored; `stdout`/`stderr` are inherited from the daemon.

By default, Eggs can only bind/connect to their own loopback port (`127.0.0.1:<port>`). If your Egg needs to call external APIs via `fetch(...)`, pass `--allow-net=<scopes>` (and optionally `--deny-private-net`) when starting `eggs`:

```sh
./zig-out/bin/eggs --entry my_egg.js --allow-net=api.example.com:443 --deny-private-net
```

`--allow-net` scopes are appended to the single `--allow-net=127.0.0.1:<port>,<scopes>` argument. On Linux, `--simple-sandbox` is passed by default; `--no-sandbox` disables it. On non-Linux hosts it is never passed.
