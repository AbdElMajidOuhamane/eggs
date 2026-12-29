---
title: Observability Reference
description: Log event fields, Prometheus metrics, stats JSON, and live Egg list response shapes.
type: reference
---

# Observability Reference

`eggs` exposes structured JSONL daemon events on `stderr`, Prometheus metrics at `GET /_eggs/metrics`, JSON counters at `GET /_eggs/stats`, and live Egg state at `GET /_eggs/list`.

## Authentication

When `--admin-token <secret>` is set, `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, alarm, and migrate control routes require:

```http
Authorization: Bearer <secret>
```

When `--admin-token` is **not** set, all of those same protected routes (including read-only stats/metrics/list) are allowed only on a loopback bind host and reject any request with a non-empty `Origin` header or `Sec-Fetch-Site: cross-site` (`403`). `/_eggs/health` stays public either way. See [API & CLI Reference](api-and-cli.md#authentication) for exact auth scope and error responses.

## Structured JSONL & Pretty TTY Logs

By default (`--log-format=auto`), `eggs` renders a compact startup card and aligned color-coded lifecycle lines when `stderr` is an interactive TTY (respecting `NO_COLOR` and `TERM=dumb`), and emits machine-readable JSONL when piped or redirected. Use `--log-format=json` to force JSONL or `--log-format=pretty` to force pretty output.

Pretty mode prints a compact startup banner (`eggs v...` binary/backend/sandbox, `listen`, `apps`, `state`, optional `scope` line for pool/zygote modes, and `auth` status) and aligned event lines with a `HH:MM:SS.mmm` UTC timestamp, badge, `app/id` target, and `k=v` extra fields. Event badges are: `HATCH` (`egg_hatch`), `DEPLOY` (`app_deploy`), `HIBERNATE` (`egg_hibernate`), `BACKUP` (`s3_backup`), `FORWARD` (`peer_forward`), `CRASH` (`egg_crash`), `ERROR` (`egg_hatch_error`, `s3_backup_error`, `s3_push_error`), `START` (`daemon_start`), `STOP` (`daemon_stop`), and `EVENT` for other events. Pretty mode prints no `daemon_start`/`daemon_stop` JSON events; shutdown prints `eggs stopped  hatches=<N> crashes=<N>`.

Daemon events in JSONL mode are emitted with `log.emit` to `stderr` as one JSON object per line:

```json
{"ts":1766000000000,"node":"node-1","event":"egg_hatch","app":"default","egg":"alpha","port":19000,"pid":1234,"epoch":1}
```

Common fields:

| Field | Meaning |
|---|---|
| `ts` | Daemon wall-clock time in epoch milliseconds |
| `node` | `--node-id` (or the generated `node-<hex>` ID when S3 is enabled and `--node-id` was not explicit) |
| `event` | Event name |
| `app` | App name (`default` for daemon-level events) |
| `egg` | Egg ID (`-` for daemon-level events) |

Extra fields are appended per event:

| Event | Extra Fields | Emitted When |
|---|---|---|
| `daemon_start` | `listen` (`"host:port"`), `idle_ms`, `backup_ms` | After `Server.create` succeeds (**JSON mode only**; pretty mode prints the 5-line startup banner) |
| `daemon_stop` | *(none)* | After the event loop returns on stopping signal (**JSON mode only**; pretty mode prints `eggs stopped  hatches=<N> crashes=<N>`) |
| `egg_hatch` | `port`, `pid`, `epoch` | After a direct `ff` Egg spawn + local lease acquisition succeeds |
| `egg_zygote_claim` | `port`, `pid` | After a standby zygote is activated for an Egg |
| `egg_hatch_error` | `err` | `spawnProcess`/pool hatch/zygote activation returns an error during a request-triggered hatch (including `StorageQuotaExceeded`, `LeaseConflict`, spawn/S3/path errors) |
| `egg_hibernate` | `epoch` | Reaped process exited `0` while slot state was `hibernating` |
| `egg_crash` | `pid` | Reaped Egg/worker process did not exit cleanly while `hibernating`, or exited from `warm`/`hatching` |
| `egg_lease_fenced` | `reason` (`ttl_expired` or `cas_conflict`) | Remote S3 lease TTL expired or renewal lost CAS; the Egg slot is fenced |
| `s3_push_error` | `err` | Post-hibernation snapshot upload failed |
| `s3_wal_backup` | `seq` | Periodic backup uploaded a WAL delta segment + manifest update |
| `s3_backup` | `epoch` | Periodic full-snapshot backup upload succeeded |
| `s3_backup_error` | `err` | Periodic full-snapshot backup upload failed |
| `peer_forward` | `peer` (`"host:port"`) | Peer owner or region peer resolved and socket created for cross-node forward |
| `app_deploy` | `reloading` | Deploy request accepted and reload flags applied |

Implementation details:

- Each event is formatted into a fixed 512-byte stack buffer. If the prefix or extra fields do not fit in JSONL mode, the event is silently dropped.
- Daemon events are formatted as JSONL or pretty lines depending on `--log-format`, but Egg processes inherit the daemon's `stdout`/`stderr`. Any `console.log`/`console.error` output from `ff` or user code appears interleaved on `stderr` as plain text.
- Bootstrapper errors use plain `console.error` messages such as `egg_boot: alarm error: ...`, `egg_boot: hibernate error: ...`, `egg_boot: checkpoint error: ...`, `egg_boot: activate error: ...`.
- Generated node IDs: when S3 is enabled and `--node-id` was not passed explicitly, `Server` generates `node-<8 lowercase hex>` for leases and all events emitted by the server. The startup banner and the main-loop `daemon_start`/`daemon_stop` events are formatted from the parsed CLI config, so they still show the configured/default `node-id` (default `node-1`) in that case; pass `--node-id` explicitly if you want the banner to match lease/event node IDs.

## Prometheus Metrics (`GET /_eggs/metrics`)

`Content-Type: text/plain; version=0.0.4; charset=utf-8`.

| Metric | Type | Value |
|---|---|---|
| `eggs_active_eggs` | gauge | Non-free Egg slots (pool `activeCount`) |
| `eggs_active_conns` | gauge | In-use connection slots |
| `eggs_active_alarms` | gauge | Active in-memory alarm table entries |
| `eggs_requests_total` | counter | Successfully parsed HTTP requests (including auth failures, control routes, and `404`s) |
| `eggs_spawns_total` | counter | Successful direct `ff` Egg spawns in `EggTable` (standby zygote/worker pool spawns are tracked separately, including the `spawns_total` printed in the shutdown summary) |
| `eggs_hibernations_total` | counter | Clean hibernation completions (direct reaped `exit 0`, pool-mode slot hibernation, and migration flush) |
| `eggs_crashes_total` | counter | Reaped Egg/worker processes not counted as clean hibernations |
| `eggs_alarms_fired_total` | counter | Due alarms popped from the table, even if dispatch is skipped/fails |
| `eggs_s3_pulls_total` | counter | Remote snapshots found and written during hatch |
| `eggs_s3_pushes_total` | counter | Post-hibernation/migration snapshot push attempts that reached upload (success, failure, or missing local `egg.db`) |
| `eggs_s3_backups_total` | counter | Periodic backup successes: either a WAL delta upload + manifest update, or a full-snapshot push (including a silent no-op if `egg.db` is missing locally) |
| `eggs_peer_forwards_total` | counter | Cross-node forward attempts after peer address resolve/socket init |
| `eggs_deploys_total` | counter | Accepted deploy requests |
| `eggs_evictions_total` | counter | LRU idle-Egg evictions triggered by `--max-active-eggs` |
| `eggs_zygote_claims_total` | counter | Standby zygotes claimed and activated for an Egg |
| `eggs_lease_fences_total` | counter | Eggs fenced due to S3 lease TTL expiry or CAS conflict |
| `eggs_upstream_pool_hits_total` | counter | Upstream keep-alive socket acquisitions that returned a pooled socket |
| `eggs_upstream_pool_misses_total` | counter | Upstream keep-alive acquisition attempts that found no matching `(port, epoch)` socket |

## Stats JSON (`GET /_eggs/stats`)

Returns the same core counters plus capacity fields and total connections/alarms (it does **not** include the newer perf/fencing counters above):

```json
{
  "active_eggs": 0,
  "max_eggs": 128,
  "active_conns": 0,
  "active_alarms": 0,
  "requests_total": 0,
  "spawns_total": 0,
  "hibernations_total": 0,
  "crashes_total": 0,
  "alarms_fired_total": 0,
  "s3_pulls_total": 0,
  "s3_pushes_total": 0,
  "s3_backups_total": 0,
  "peer_forwards_total": 0,
  "deploys_total": 0
}
```

Field semantics:

- `requests_total` increments after a request head parses successfully (including auth failures, `404`s, and control requests; parse errors do not increment it).
- `s3_pulls_total` increments when a remote snapshot was found and written locally.
- `s3_pushes_total` increments for each post-hibernate/pool/migration push attempt that reaches the upload call, including failed pushes (and when `egg.db` does not exist locally, since `pushSnapshot` returns silently).
- `s3_backups_total` increments whenever `backupEgg` either ships a WAL delta successfully or its full `pushSnapshot` call returns without error (including a silent no-op if `egg.db` does not exist locally).

The response is formatted into a fixed 768-byte buffer.

## Inspecting Live Eggs (`GET /_eggs/list`)

Returns all non-free slots, including `hatching` and still-exiting `hibernating` slots:

```json
{
  "eggs": [
    {
      "app": "default",
      "id": "alpha",
      "state": "warm",
      "port": 19000,
      "pid": 1234,
      "epoch": 1,
      "in_flight": 0
    }
  ]
}
```

- `state`: `hatching`, `warm`, or `hibernating`.
- `port`: assigned loopback port. Default process Eggs use `--base-port + slot_index`; zygote-activated Eggs keep their zygote port (`--base-port + 128 + zygote_slot`); pool-mode Eggs use their worker's port (`--base-port + 192 + worker_index`).
- `epoch`: remote lease epoch when S3 is enabled, otherwise local lease epoch; resets to `0` when a slot is cleared into `free` or allocated anew (slot generations are tracked internally for keep-alive safety).
- `pid`: `0` before spawn or after process exit/clear; in pool mode this is the shared worker PID.
- `in_flight`: active proxied request/WebSocket/SSE count. Alarm dispatches and internal control calls do not increment it. Parked WS/SSE connections (after `--ws-hibernate-ms` idle) release their Egg reference, so `in_flight` can be `0` while the client socket remains open.
- `pid`/`port`/`epoch` may be `0` while a hatch is still in progress, and `hibernating` entries remain visible until the process exits and the slot is reaped (pool-mode hibernate clears synchronously).
- The list is assembled into a fixed 32 KB buffer, so very large numbers of slots may not all fit in one response.

## Rolling Deploys

`POST /_eggs/deploy` and the `eggs deploy` CLI update an app entry path and mark/roll existing slots; they also invalidate that app's standby zygotes and (in pool mode) workers. See [Deploy New Code](../how-to/deploy-new-code.md) for the reload rules.

## Related

- [Observe and Monitor](../how-to/observe-and-monitor.md) — task-focused setup steps.
- [API & CLI Reference](api-and-cli.md) — endpoint responses and status codes.
- [Alarm Lifecycle](../explanation/alarm-lifecycle.md) — counter semantics for alarms.
