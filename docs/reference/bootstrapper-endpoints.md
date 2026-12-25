---
title: Bootstrapper Endpoints
description: Internal /__eggs/* routes served by runtime/egg_boot.js and the hibernation sequence.
type: reference
---

# Bootstrapper Endpoints

`runtime/egg_boot.js` serves internal routes for the `eggs` daemon. These are daemon↔bootstrapper internals. They are not authenticated by `eggs` and are served before user `fetch`, so avoid routing arbitrary client paths to `/__eggs/*` if that matters to your app.

## Routes

| Route | Behavior |
|---|---|
| `GET /__eggs/health` | Returns `200 "ok"` |
| `POST /__eggs/checkpoint` | Runs `PRAGMA wal_checkpoint(PASSIVE)`; returns `200 checkpoint_ok` or `500 checkpoint_error` |
| `POST /__eggs/alarm` | Calls `await mod.onAlarm(ctx)` if present; returns `200 alarm_ok` or `500 alarm_error` |
| `POST /__eggs/hibernate` | Runs the hibernation sequence below; returns `200 hibernating` |

## Hibernation Sequence

On `POST /__eggs/hibernate`, the bootstrapper:

1. Guards against duplicate hibernation with a `hibernating` flag.
2. Calls `await mod.onHibernate(ctx)` if exported.
3. Runs `PRAGMA wal_checkpoint(TRUNCATE)` and `db.close()`.
4. Schedules `process.exit(0)` after 5 ms and returns `"hibernating"`.

The hook, checkpoint, and `db.close()` are inside the same `try/catch`. If `onHibernate` throws, the error is logged (`egg_boot: hibernate error`) and the remaining checkpoint/close steps are skipped, but the process still exits `0` after 5 ms. Keep `onHibernate` non-throwing and do not close the database yourself.

## Related

- [Egg Runtime API](egg-runtime-api.md) — module contract and `ctx` methods.
- [Write an Egg](../how-to/write-an-egg.md) — how to implement handlers and hooks.
- [Troubleshooting](../how-to/troubleshoot.md#hibernation-and-database-cautions) — hibernation failure modes.
