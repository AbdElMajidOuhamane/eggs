---
title: Alarm Lifecycle
description: Understand how the daemon sweeps, stores, fires, and drops durable alarms.
type: explanation
---

# Alarm Lifecycle

Alarms let an Egg wake itself later — for retries, follow-ups, or periodic checks — even after it has hibernated. `eggs` keeps two representations of an alarm: `<egg_dir>/alarm.txt` inside the Egg directory (written by the Egg via `ctx.setAlarm`) and an in-memory `AlarmTable` entry in the daemon. Understanding how the two interact explains most alarm behavior and caveats.

For task-focused steps, see [Schedule and Handle Alarms](../how-to/schedule-alarms.md).

## How the Daemon Fires Alarms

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

## Persistence and Cancellation

- `ctx.setAlarm` writes to disk inside the Egg directory, so it survives hibernation and is re-synced on future warm sweeps as long as the directory/file exists. `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt` directly from JS (single `fs.writeFile`, no temp/rename). Delays are clamped to `>= 0` and floored to an integer, and the alarm fires on the wall clock, not a monotonic timer.
- `POST /_eggs/alarm/<id>?in_ms=<N>` (and the `/apps/<app>/...` variant) inserts/updates the alarm in the daemon's in-memory `AlarmTable` and, if that Egg currently has a resident slot with a known directory, also writes `alarm.txt` atomically via temp file + rename. Missing/invalid/negative `in_ms` is treated as `0`.
- Control-API alarms for an Egg that has **never been hatched** exist only in the daemon's in-memory table and are lost on daemon restart.
- Alarms are not replicated to S3.
- `ctx.cancelAlarm()` only deletes `alarm.txt`. The warm sweep only upserts from the file; it does not remove existing `AlarmTable` entries when the file disappears. If the sweep already observed the file, use the control API `DELETE /_eggs/alarm/<id>` (or the app variant) to cancel the in-memory entry and the file together.

## Delivery Guarantees

Alarm delivery is **at-most-once**: an alarm is popped and counted as fired, but if the target Egg is hibernating, cannot be spawned, or another node owns its lease, the alarm is dropped rather than retried. Design handlers to be idempotent and reschedule themselves if work needs to continue.

## Related

- [Schedule and Handle Alarms](../how-to/schedule-alarms.md) — task-focused steps.
- [Egg Runtime API](../reference/egg-runtime-api.md) — `ctx.setAlarm` / `ctx.cancelAlarm`.
- [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md) — internal `/__eggs/alarm` route.
- [API & CLI Reference](../reference/api-and-cli.md#daemon-control-api-_eggs) — alarm control endpoints.
- [Troubleshooting](../how-to/troubleshoot.md#alarms) — alarm failure modes.
