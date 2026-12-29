---
title: Egg Runtime API
description: Module contract, req and ctx objects, and database behavior inside an Egg process.
type: reference
---

# Egg Runtime API

This reference describes the interface `runtime/egg_boot.js` provides to an Egg module running inside a Fairyfly `ff` process (and notes the differences in `runtime/egg_pool_worker.js` for `--isolation=pool`). Both scripts are embedded in the `eggs` binary and materialized to `<data_dir>/.runtime/` at startup; override them with `--boot-js` / `--pool-boot-js`.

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

- If `mod.websocket` is a function, it is called once at boot with `ctx` and its return value is passed to Fairyfly's `http.serve` as `websocket`. Otherwise `mod.websocket` is passed through as-is. Handler methods are `open(ws)`, `message(ws, data)`, and `close(ws, code, reason)` (all optional in practice).
- `onAlarm` and `onHibernate` are looked up as functions on `mod` when the corresponding internal endpoint is called.
- `eggs` does not parse WebSocket frames for normal forwarding. It preserves the `Connection` and `Upgrade` headers, forwards the request head, and switches to a bidirectional raw TCP tunnel after writing the upstream request. (When `--ws-hibernate-ms` parks an idle client connection, the daemon parses and locally answers WebSocket ping/close control frames; see the [API & CLI Reference](api-and-cli.md#cli-flags-eggs).)
- An open WebSocket/SSE connection counts in `in_flight` for the Egg, so a warm Egg with active connections will not idle-hibernate or complete a rolling deploy reload until those connections close. With `--ws-hibernate-ms > 0`, idle connections are parked after the configured idle period once their upstream close/completions drain, their Egg reference is released so the Egg can hibernate, and a new message (or next alarm/request/wake) reconnects them. Parked WebSocket pings are answered locally; SSE connections receive `: keepalive` comments every 15 s.
- Each Egg process has its own module state and its own `egg.db`. Module-level variables reset when the process hibernates and re-hatches; the database file persists.
- In `--isolation=pool`, `runtime/egg_pool_worker.js` imports the module once per worker and multiplexes multiple Eggs through a bounded LRU context map (up to 64 contexts per worker). Each Egg gets its own `ctx`/`Database` handle, but module-level variables are shared by Eggs handled by that worker. The pool worker currently wires `fetch`, `onAlarm`, and `onHibernate`; `mod.websocket` is only wired by `runtime/egg_boot.js`, so inbound WebSocket apps need `--isolation=process`.
- Standby zygotes (`--zygote-pool`) are spawned with `runtime/egg_boot.js` using `EGG_STANDBY=1`. The module is imported and `mod.websocket(ctx)` is configured before activation, while `ctx.db` is `null` and `ctx.dir` is `""`; activation opens the Egg database and updates `ctx.id`/`ctx.db`/`ctx.dir` before serving user requests. User requests arriving at an unactivated standby get `503 "not_activated"`.
- Internal endpoints (`/__eggs/*`) require the per-process `X-Eggs-Internal-Token` (constant-time compared); clients cannot spoof it because the daemon strips the header on forwards and blocks normalized `/__eggs` targets on Egg routes.

## The `req` Object

`runtime/egg_boot.js` (and `runtime/egg_pool_worker.js`) wraps the values passed by Fairyfly's `http.serve(url, method, body, headers)` callback into a lightweight request object:

| Property / Method | Description |
|---|---|
| `req.url` | URL string passed to `http.serve`: the forwarded path + query for path routes, or the original request target for `X-Egg-Id` routes |
| `req.method` | HTTP method (`"GET"`, `"POST"`, etc.) |
| `req.headers` | The `headers` value from Fairyfly's `http.serve` callback (includes forwarded headers; path routes set `X-Egg-Id`, pool mode adds `X-Egg-Dir`). It may be a `Headers` instance or plain object depending on runtime/handler usage; read case-insensitively (examples use a `getHeader` helper handling both) |
| `req.body` | The `body` value from Fairyfly's `http.serve` callback |
| `req.text()` | Returns `body ?? ""` |
| `req.json()` | Returns `body ? JSON.parse(body) : null` (throws on invalid JSON in a truthy body) |

Return a standard Fairyfly `Response` (for example `new Response(...)`, `Response.json(...)`, `Response.file(...)`, or a `ReadableStream` body). `eggs` streams the response through fixed buffers; `Content-Length`-framed responses can use upstream keep-alive pooling, while chunked/SSE/streaming responses are forwarded until close. For SSE, return `Content-Type: text/event-stream` with a `ReadableStream`.

## The `ctx` Object

| Property / Method | Behavior |
|---|---|
| `ctx.id` | Egg ID from `EGG_ID` (`[a-zA-Z0-9_-]`, 1..64 chars for routed IDs); in standby zygotes it updates after `/__eggs/activate` |
| `ctx.db` | Open Fairyfly `Database` handle created with `Database.open(EGG_DB)` for `<egg_dir>/egg.db`; `null` in a standby zygote until activated. Uses the synchronous `Database` API (`exec`, `execNoArgs`, `row`, `rows`) |
| `ctx.dir` | Absolute path to the Egg's private directory (`<egg_dir>`), exposed as a getter in process mode; in pool mode it comes from the daemon's `X-Egg-Dir` header, and in a standby zygote it is `""` until `/__eggs/activate` updates it |
| `ctx.setAlarm(delayMs)` | Computes `Date.now() + Math.max(0, Math.floor(Number(delayMs) || 0))`, writes `<egg_dir>/alarm.txt` containing `<fireAt>\n` (single `fs.writeFile`, no temp/rename), and returns `fireAt` (wall-clock epoch ms). It does not immediately upload S3 `alarm.json` |
| `ctx.cancelAlarm()` | Deletes `<egg_dir>/alarm.txt` if it exists; returns nothing. Does not remove a daemon `AlarmTable` entry or S3 `alarm.json`; use the control API `DELETE` when an alarm was already observed |
| `ctx.backup()` | If no database is open returns `false`; otherwise runs `PRAGMA wal_checkpoint(PASSIVE)` and returns `true` |
| `ctx.serialize()` | If no database/path is available returns `null`; otherwise runs `PRAGMA wal_checkpoint(PASSIVE)` and returns the bytes of `<egg_dir>/egg.db` (`fs.readFile(eggDbPath)`) |

> **Do not call `ctx.db.close()`** inside `fetch`, `onAlarm`, or WebSocket handlers. The bootstrapper/pool worker keeps the database open while the Egg is warm and closes it during hibernation or context eviction. Keep `onHibernate` fast and non-throwing: if it throws in process mode, the bootstrapper logs `egg_boot: hibernate error`, skips the TRUNCATE checkpoint and `db.close()`, and still exits `0`.

## SQLite Database

`runtime/egg_boot.js` opens `egg.db` and configures WAL mode immediately at boot (or at `/__eggs/activate` for standby zygotes); `runtime/egg_pool_worker.js` does the same when opening a per-Egg context:

```js
const db = Database.open(eggDbPath);
db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
```

Checkpoint behavior in the bootstrapper/pool worker:

- Periodic checkpoint endpoint `/__eggs/checkpoint`: `PRAGMA wal_checkpoint(PASSIVE)`.
- `ctx.backup()` and `ctx.serialize()`: `PRAGMA wal_checkpoint(PASSIVE)` before returning.
- Hibernation (`/__eggs/hibernate`): `PRAGMA wal_checkpoint(TRUNCATE)` followed by `db.close()` and process exit (`runtime/egg_boot.js`) or context removal (`runtime/egg_pool_worker.js`).
- Pool worker LRU context eviction (over 64 contexts): closes the oldest context with `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()` without calling `onHibernate`.

See [Bootstrapper Endpoints](bootstrapper-endpoints.md) for the full hibernation sequence, internal authentication, and endpoint table.

## Related

- [Write an Egg](../how-to/write-an-egg.md) — task-focused examples for these APIs.
- [Bootstrapper Endpoints](bootstrapper-endpoints.md) — internal `/__eggs/*` routes.
- [Alarm Lifecycle](../explanation/alarm-lifecycle.md) — how alarms are swept and delivered.
- [Limits and Defaults](limits-and-defaults.md) — capacity and buffer constants.
