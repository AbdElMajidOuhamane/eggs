# Observability

`eggs` exposes structured JSONL daemon events on `stderr`, Prometheus metrics at `GET /_eggs/metrics`, and JSON counters at `GET /_eggs/stats`.

## Authentication

When `--admin-token <secret>` is set, `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, and alarm control routes require:

```http
Authorization: Bearer <secret>
```

`/_eggs/health` stays public. See [API & CLI Reference](api-reference.md) for exact auth scope and error responses.

## Structured JSONL & Pretty TTY Logs

By default (`--log-format=auto`), `eggs` renders a compact startup card and aligned color-coded lifecycle lines when `stderr` is an interactive TTY (respecting `NO_COLOR` and `TERM=dumb`), and emits machine-readable JSONL when piped or redirected. Use `--log-format=json` to force JSONL or `--log-format=pretty` to force pretty output.

Daemon events in JSONL mode are emitted with `log.emit` to `stderr` as one JSON object per line:

```json
{"ts":1766000000000,"node":"node-1","event":"egg_hatch","app":"default","egg":"alpha","port":19000,"pid":1234,"epoch":1}
```

Common fields:

| Field | Meaning |
|---|---|
| `ts` | Daemon wall-clock time in epoch milliseconds |
| `node` | `--node-id` |
| `event` | Event name |
| `app` | App name (`default` for daemon-level events) |
| `egg` | Egg ID (`-` for daemon-level events) |

Extra fields are appended per event:

| Event | Extra Fields | Emitted When |
|---|---|---|
| `daemon_start` | `listen` (`"host:port"`), `idle_ms`, `backup_ms` | After `Server.create` succeeds (**JSON mode only**; pretty mode prints the 5-line startup banner) |
| `daemon_stop` | *(none)* | After the event loop returns on stopping signal (**JSON mode only**; pretty mode prints `eggs stopped  hatches=<N> crashes=<N>`) |
| `egg_hatch` | `port`, `pid`, `epoch` | After `ff` spawn + local lease acquisition succeeds |
| `egg_hatch_error` | `err` | `spawnProcess` returns an error during a request-triggered hatch |
| `egg_hibernate` | `epoch` | Reaped process exited `0` while slot state was `hibernating` |
| `egg_crash` | `pid` | Reaped process did not exit cleanly while `hibernating`, or exited from `warm`/`hatching` |
| `s3_push_error` | `err` | Post-hibernation snapshot upload failed |
| `s3_backup` | `epoch` | Periodic backup upload succeeded |
| `s3_backup_error` | `err` | Periodic backup upload failed |
| `peer_forward` | `peer` (`"host:port"`) | Peer owner resolved and socket created for cross-node forward |
| `app_deploy` | `reloading` | Deploy request accepted and reload flags applied |

Implementation details:

- Each event is formatted into a fixed 512-byte stack buffer. If the prefix or extra fields do not fit in JSONL mode, the event is silently dropped.
- Daemon events are formatted as JSONL or pretty lines depending on `--log-format`, but Egg processes inherit the daemon's `stdout`/`stderr`. Any `console.log`/`console.error` output from `ff` or user code appears interleaved on `stderr` as plain text.
- Bootstrapper errors use plain `console.error` messages such as `egg_boot: alarm error: ...`, `egg_boot: hibernate error: ...`, `egg_boot: checkpoint error: ...`.

## Prometheus Metrics (`GET /_eggs/metrics`)

`Content-Type: text/plain; version=0.0.4; charset=utf-8`.

| Metric | Type | Value |
|---|---|---|
| `eggs_active_eggs` | gauge | Non-free Egg slots (pool `activeCount`) |
| `eggs_active_conns` | gauge | In-use connection slots |
| `eggs_active_alarms` | gauge | Active in-memory alarm table entries |
| `eggs_requests_total` | counter | Successfully parsed HTTP requests (including auth failures, control routes, and `404`s) |
| `eggs_spawns_total` | counter | Successful `ff` process spawns |
| `eggs_hibernations_total` | counter | Clean hibernation exits (`exit 0` while state `hibernating`) |
| `eggs_crashes_total` | counter | Reaped processes not counted as clean hibernations |
| `eggs_alarms_fired_total` | counter | Due alarms popped from the table, even if dispatch is skipped/fails |
| `eggs_s3_pulls_total` | counter | Remote snapshots found and written during hatch |
| `eggs_s3_pushes_total` | counter | Post-hibernation snapshot push attempts that reached upload (success, failure, or missing local `egg.db`) |
| `eggs_s3_backups_total` | counter | Periodic backup calls where `pushSnapshot` returned without error (including a silent no-op if `egg.db` is missing locally) |
| `eggs_peer_forwards_total` | counter | Cross-node forward attempts after peer address resolve/socket init |
| `eggs_deploys_total` | counter | Accepted deploy requests |

## Stats JSON (`GET /_eggs/stats`)

Returns the same counters plus capacity fields and total connections/alarms:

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
- `port`: assigned loopback port (`--base-port + slot_index`).
- `pid`: `0` before spawn or after process exit/clear.
- `epoch`: remote lease epoch when S3 is enabled, otherwise local lease epoch.
- `in_flight`: active proxied request/WebSocket count. Alarm dispatches and internal control calls do not increment it.
- The list is assembled into a fixed 8 KB buffer, so very large numbers of slots may not all fit in one response.

## Rolling Deploys

`POST /_eggs/deploy` and the `eggs deploy` CLI update an app entry path and mark/roll existing slots. See [Deployment & S3 Sync](deployment-and-s3.md#rolling-deploy) for the exact reload rules.
