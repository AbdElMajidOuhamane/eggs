---
title: Egg Runtime API
description: Module contract, req and ctx objects, and database behavior inside an Egg process.
type: reference
---

# Egg Runtime API

This reference describes the interface `runtime/egg_boot.js` provides to an Egg module running inside a Fairyfly `ff` process.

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
- `eggs` does not parse WebSocket frames. It preserves the `Connection` and `Upgrade` headers, forwards the request head, and switches to a bidirectional raw TCP tunnel after writing the upstream request.
- An open WebSocket is counted in `in_flight` for the Egg, so a warm Egg with active WebSocket connections will not idle-hibernate or complete a rolling deploy reload until those connections close.
- Each Egg process has its own module state and its own `egg.db`. Module-level variables reset when the process hibernates and re-hatches; the database file persists.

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

## SQLite Database

`runtime/egg_boot.js` opens `egg.db` and configures WAL mode immediately at boot:

```js
const db = Database.open(eggDbPath);
db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
```

Checkpoint behavior in the bootstrapper:

- Periodic checkpoint endpoint `/__eggs/checkpoint`: `PRAGMA wal_checkpoint(PASSIVE)`.
- Hibernation: `PRAGMA wal_checkpoint(TRUNCATE)` followed by `db.close()`.

See [Bootstrapper Endpoints](bootstrapper-endpoints.md) for the full hibernation sequence and endpoint table.

## Related

- [Write an Egg](../how-to/write-an-egg.md) — task-focused examples for these APIs.
- [Bootstrapper Endpoints](bootstrapper-endpoints.md) — internal `/__eggs/*` routes.
- [Alarm Lifecycle](../explanation/alarm-lifecycle.md) — how alarms are swept and delivered.
- [Limits and Defaults](limits-and-defaults.md) — capacity and buffer constants.
