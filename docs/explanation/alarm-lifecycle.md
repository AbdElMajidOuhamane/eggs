---
title: Alarm Lifecycle
description: Understand how the daemon sweeps, stores, fires, and drops durable alarms, including S3 replication and remote discovery.
type: explanation
---

# Alarm Lifecycle

Alarms let an Egg wake itself later — for retries, follow-ups, or periodic checks — even after it has hibernated. `eggs` keeps representations of an alarm in `<egg_dir>/alarm.txt` inside the Egg directory (written by the Egg via `ctx.setAlarm` or the control API), an in-memory `AlarmTable` entry in the daemon, and optionally `/<bucket>/eggs/<app>/<id>/alarm.json` in S3. Understanding how these interact explains most alarm behavior and caveats.

For task-focused steps, see [Schedule and Handle Alarms](../how-to/schedule-alarms.md).

## How the Daemon Fires Alarms

The daemon runs a 100 ms sweep timer:

1. While an Egg is `warm`, each sweep reads `<egg_dir>/alarm.txt` if present and upserts its timestamp into `AlarmTable`. When S3 is enabled, the sweep also submits an `alarm.json` upload and deletes the local `alarm.txt` handoff file.
2. Due alarms (`fire_at_ms <= wall-clock now`) are popped from the table, at most **16 per sweep**.
3. `alarms_fired_total` increments as soon as an alarm is popped, even if delivery is skipped or fails.
4. Dispatch behavior:
   - **Warm**: deletes `alarm.txt` (and remote `alarm.json` when S3 is enabled), updates `last_active_ms`, and sends `POST /__eggs/alarm` to the Egg (pool mode appends `?id=<id>` and sends `X-Egg-Dir`). The bootstrapper calls `mod.onAlarm(ctx)` if present and returns `alarm_ok`; errors are logged and return `500`. The daemon does not retry and does not count alarm delivery in `in_flight`.
   - **Hatching**: marks the slot's `pending_alarm` flag. Once the loopback port/worker is ready, it deletes local and remote alarm state and sends `POST /__eggs/alarm` (after waking waiting HTTP connections).
   - **Hibernating**: the popped alarm is discarded.
   - **Not resident**: the daemon evicts an LRU idle Egg if `--max-active-eggs` is at capacity, allocates a slot, and hatches the Egg (with the same S3 lease/pull flow as a request). Once immediately warm (pool/zygote), it deletes local/remote alarm state, sends `POST /__eggs/alarm`, and wakes parked SSE for that Egg; if spawned hatching, it sets `pending_alarm`. If the slot cannot be allocated, spawning fails, or another node owns the lease, the popped alarm is dropped.
5. When a process exits, the daemon also reads `alarm.txt` (if present) and upserts it into `AlarmTable` before releasing the slot; with S3 enabled, it replicates `alarm.json` and deletes local `alarm.txt`.

## Persistence, S3 Replication, and Cancellation

- `ctx.setAlarm(delayMs)` writes `<egg_dir>/alarm.txt` directly from JS (single `fs.writeFile`, no temp/rename). Without S3 it persists on disk across hibernation. With S3 enabled, the 100 ms warm sweep, hibernation reap, and migration replicate it to S3 `alarm.json` and delete local `alarm.txt` so stale local files cannot double-fire when an Egg migrates between nodes. Delays are clamped to `>= 0` and floored to an integer; the alarm fires on the wall clock, not a monotonic timer.
- `POST /_eggs/alarm/<id>?in_ms=<N>` (and the `/apps/<app>/...` variant) inserts/updates the alarm in the daemon's in-memory `AlarmTable`. Without S3 it also writes `alarm.txt` atomically via temp file + rename if that Egg currently has a resident slot with a known directory. With S3 enabled it skips writing local `alarm.txt` and PUTs `/<bucket>/eggs/<app>/<id>/alarm.json` containing `{"app","id","fire_at_ms","region"}` (upload errors ignored).
- `DELETE /_eggs/.../alarm/<id>` removes the in-memory entry, deletes `alarm.txt` if resident, and deletes remote `alarm.json` when S3 is enabled.
- On S3 cold hatch (both sync and async paths), any stale local `alarm.txt` is deleted so `alarm.json` is the single durable source of truth. On migration release and `.owned_by_peer` redirects in S3 mode, stale local `AlarmTable` entries and `alarm.txt` are cleared.
- `in_ms` is clamped to `MAX_ALARM_DELAY_MS` (365 days); missing/invalid/negative values are treated as `0`.
- Without S3, control-API alarms for an Egg that has **never been hatched** exist only in the daemon's in-memory table and are lost on daemon restart. With S3 enabled, the remote `alarm.json` persists and another (or restarted) node can discover it via the periodic scan below.
- `ctx.cancelAlarm()` only deletes `alarm.txt`. The warm sweep only upserts from the file; it does not remove existing `AlarmTable` entries when the file disappears. If the sweep already observed the file, use the control API `DELETE /_eggs/alarm/<id>` (or the app variant) to cancel the in-memory entry, file, and remote object together.

## Remote Alarm Discovery (S3)

When S3 is enabled and `--alarm-scan-ms > 0` (default 5000 ms), `sweepRemoteAlarms` periodically sends `GET /<bucket>?list-type=2&prefix=eggs%2F` (ListObjectsV2), parses up to 32 `<Key>` entries matching the exact shape `eggs/<app>/<id>/alarm.json` with valid app/Egg names, skips unknown apps (apps not registered on this daemon), skips Eggs already resident or already in `AlarmTable`, and pulls `fire_at_ms` into the table. This is how a node that did not receive the original request can discover and fire a crashed node's alarm (for example after a `SIGKILL`).

At hatch completion, if there is no pending local alarm, the daemon also calls `pullRemoteAlarm` and upserts a remote alarm for that Egg into `AlarmTable`.

## Delivery Guarantees

Alarm delivery is **at-most-once**: an alarm is popped and counted as fired, but if the target Egg is hibernating, cannot be spawned, or another node owns its lease, the alarm is dropped rather than retried. Design handlers to be idempotent and reschedule themselves if work needs to continue.

## Related

- [Schedule and Handle Alarms](../how-to/schedule-alarms.md) — task-focused steps.
- [Egg Runtime API](../reference/egg-runtime-api.md) — `ctx.setAlarm` / `ctx.cancelAlarm`.
- [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md) — internal `/__eggs/alarm` route.
- [API & CLI Reference](../reference/api-and-cli.md#daemon-control-api-_eggs) — alarm control endpoints.
- [Troubleshooting](../how-to/troubleshoot.md#alarms) — alarm failure modes.
