---
title: Schedule and Handle Alarms
description: Schedule, handle, and cancel durable wake-up alarms from Egg code and the control API.
type: how-to
audience: competent users
---

# Schedule and Handle Alarms

This guide shows how to make an Egg wake itself up later: schedule an alarm from JavaScript or the control API, handle it in `onAlarm`, and cancel it.

**Prerequisites:** a working Egg module. See [Write an Egg](write-an-egg.md).

## 1. Schedule from JavaScript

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
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS events (kind TEXT, ts INTEGER)");
    ctx.db.exec("INSERT INTO events (kind, ts) VALUES (?, ?)", ["alarm", Date.now()]);
  },
};
```

`ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt` and returns the wall-clock epoch time (ms) at which the alarm will fire. Delays are clamped to `>= 0` and floored to an integer.

**Success check:** after calling `/remind`, `<data_dir>/eggs/<id>/alarm.txt` exists until the alarm fires, then the event appears in the `events` table.

## 2. Schedule or Cancel from the Control API

Use the control API when you want a process outside the Egg to schedule or cancel an alarm:

```sh
# Schedule an alarm 500 ms from now on app "chat", Egg "room-1"
curl -s -X POST "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1?in_ms=500"

# Cancel it, removing the in-memory entry, alarm.txt, and remote alarm.json
curl -s -X DELETE "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1"
```

For the default app, omit the `/apps/<app>` prefix:

```sh
curl -s -X POST "http://127.0.0.1:8787/_eggs/alarm/alpha?in_ms=500"
curl -s -X DELETE "http://127.0.0.1:8787/_eggs/alarm/alpha"
```

Missing, invalid, or negative `in_ms` is treated as `0` (fire immediately); values are capped at 365 days (`MAX_ALARM_DELAY_MS`). When `--admin-token` is set, these routes require `Authorization: Bearer <secret>`. Without a token, control routes require a loopback bind host and reject any request with a non-empty `Origin` header or `Sec-Fetch-Site: cross-site` with `403`.

When S3 is configured, the control API also writes/deletes `/<bucket>/eggs/<app>/<id>/alarm.json`; other nodes can discover it via the `--alarm-scan-ms` `ListObjectsV2` scan.

**Success check:** the `POST` response contains `fire_at_ms`; the `DELETE` response contains `canceled`.

## 3. Cancel from JavaScript

`ctx.cancelAlarm()` deletes `<egg_dir>/alarm.txt`. Use the control API `DELETE` if the 100 ms sweep has already observed the file, because `cancelAlarm()` does not remove the in-memory `AlarmTable` entry (or any S3 `alarm.json`) — see [Alarm Lifecycle](../explanation/alarm-lifecycle.md#persistence-s3-replication-and-cancellation).

## Caveats

- Alarms don't fire while an Egg is in the `hibernating` state; the due alarm is discarded.
- Dispatch is at-most-once, and at most 16 due alarms are processed per 100 ms sweep.
- S3 `alarm.json` replication is driven by the control API (not `ctx.setAlarm`) and remote discovery is bounded (32 keys per scan). Without S3, control-API alarms for never-hatched Eggs are memory-only and lost on daemon restart.

See [Alarm Lifecycle](../explanation/alarm-lifecycle.md) for the full mechanism and [Troubleshooting](troubleshoot.md#alarms) for failure modes.

## Related

- [Egg Runtime API](../reference/egg-runtime-api.md) — `ctx.setAlarm` and `ctx.cancelAlarm` details.
- [API & CLI Reference](../reference/api-and-cli.md#daemon-control-api-_eggs) — exact alarm endpoint responses.
- [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md) — internal `/__eggs/alarm` route.
