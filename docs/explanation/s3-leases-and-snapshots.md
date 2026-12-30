---
title: S3 Leases and Snapshots
description: Understand hatch leases, lease TTL/renewal/fencing, cross-node forwarding, snapshots, WAL shipping, remote alarms, and periodic backups.
type: explanation
---

# S3 Leases and Snapshots

When several `eggs` nodes share an S3-compatible bucket, they need a way to decide **which node owns a given Egg** at any moment, and a way to move that Egg's SQLite state (and alarms) between nodes across hibernations. `eggs` solves this with conditional remote leases, `egg.db` snapshots, incremental WAL segments/manifests, and replicated `alarm.json` objects.

S3 features activate only when **both** `--s3-endpoint` and `--s3-bucket` are set. The endpoint must start with `http://` or `https://`; only `host[:port]` is parsed (any URL path after the host is ignored), and hostnames are resolved via `storage.resolveHostPort` (IP-literal fast path + bounded `getaddrinfo`). Requests use path-style URLs and are sent with `Host`, `x-amz-date`, and `x-amz-content-sha256` headers. When running the daemon with S3 enabled, `S3WorkerPool` (`src/storage/s3_worker.zig`: 4 worker threads, bounded `RingQueue` with `MAX_S3_JOBS = 64` / `MAX_S3_DONE = 128`, `in_flight` backpressure, and `xev.Async` wakeup) offloads cold-hatch lease/pull, lease renewal, backups, hibernation pushes, and remote alarm scans/writes off the main event loop, guarding every slot mutation with `slot_gen`. AWS SigV4 signing is added only when **both** `--s3-access-key` and `--s3-secret-key` are set. For `https://` endpoints, CA certificates are loaded unless `--s3-insecure-tls` is passed, which disables certificate verification. When S3 is enabled and `--node-id` is not explicitly given, the daemon generates a random `node-<8 hex chars>` ID for leases and server-emitted events. S3 connects use non-blocking connect with `S3_IO_TIMEOUT_SEC` (10 s), `TCP_NODELAY`, plus send/receive socket timeouts; response bodies are capped at `MAX_SNAPSHOT_BYTES + 8 KB`; ETags accepted from responses and sent in `If-Match`/`If-None-Match` must be 1..128 non-space printable ASCII bytes (`0x21`–`0x7e`), otherwise they are ignored/rejected with `HttpError`.

For setup steps, see [Sync State with S3](../how-to/sync-state-with-s3.md). For keys, see [Remote Object Keys](../reference/limits-and-defaults.md#remote-object-keys).

## Hatch Flow (Pre-Spawn)

When a request or due alarm needs a cold Egg:

1. **Create local directory**: `<data_dir>/eggs/<id>/` for `default`, or `<data_dir>/apps/<app>/eggs/<id>/`.
2. **Acquire remote lease** (`GET` then conditional `PUT`):
   - `GET /<bucket>/eggs/<app>/<id>/lease.json`.
   - If `200` and the JSON has `"state":"active"` with a different `"node"`, a parseable `"addr"`, and `expires_ms` is absent/0 or in the future, the daemon treats that node as the owner. It clears the local slot and transparently forwards the request/WebSocket to the peer instead of spawning (see [Cross-Node Forwarding](#cross-node-forwarding--region-affinity)). An active lease whose `expires_ms` has passed is ignored, allowing a new owner to take over.
   - Otherwise `404` is treated as epoch `0`; `200` uses the existing epoch and ETag. Other non-`200`/`404` statuses fail the hatch with `500`.
   - `PUT` the incremented epoch using this compact JSON payload (TTL 60 s via `expires_ms`):

     ```json
     {"epoch":2,"node":"node-1","region":"default","addr":"10.0.0.11:8787","pid":1234,"acquired_ms":123456789,"expires_ms":123456789,"state":"active"}
     ```

     The `PUT` includes `If-None-Match: *` when there was no previous ETag (a `404`, or a `200` without an `ETag` header), or `If-Match: <etag>` when the previous `GET` returned an ETag.
   - On `412` or `409`, the daemon re-`GET`s `lease.json`: if another peer now owns it, the request is forwarded to that peer (subject to `--allow-peer`/forbidden-IP checks); otherwise the hatch fails with `409 {"error":"remote lease conflict"}`.
3. **Pull snapshot and WAL tail**: `GET /<bucket>/eggs/<app>/<id>/egg.db`. A `404` means no snapshot exists; a `2xx` body is validated for the SQLite header magic and written to `<egg_db>.tmp` and renamed over `egg.db` (local `-wal`/`-shm` are removed first). Non-`2xx`/`404` or invalid bodies fail the hatch with `500`. Successful pulls increment `s3_pulls_total`.
   - Next the daemon reads `snapshot.json` (`{"epoch":N}`, ignored if missing/invalid) and `manifest.json`. WAL replay is skipped when `base_epoch == 0`, when `manifest.base_epoch < snapshot.json.epoch` (manifest is older than the installed snapshot), or when `manifest.base_epoch >= current lease epoch` (segment epoch is not older than the lease/epoch that owns this hatch). Otherwise, if `wal_seq != 0`, it downloads `wal/<base_epoch>/<seq>.wal` for `1..min(wal_seq, MAX_WAL_SEGMENTS = 128)` in order. The sum of downloaded segment bytes must not exceed `MAX_SNAPSHOT_BYTES` (32 MB). The assembled WAL must pass SQLite header/frame checksum validation and match its exact valid length; on any missing/oversized/corrupt/failed segment the local WAL/SHM are removed and the base snapshot is kept.
4. **Spawn `ff`** (or claim a standby zygote / pool worker) with the bootstrapper and permission/cap flags (see [Configure Permissions and Sandboxing](../how-to/configure-permissions.md)).
5. **Write local lease** `<egg_dir>/lease.txt` with the local monotonic epoch/pid (`acquireLease`). With S3 enabled, the epoch reported in `/_eggs/list` and logs is the remote lease epoch; without S3 it is the local lease epoch.

The `addr` stored in the remote lease comes from `--advertise-addr`, or defaults to `<--host>:<--port>`. It must be reachable by peer nodes and use the `host:port` form (the peer parser splits on the last `:`).

## Lease TTL, Renewal, and Fencing

The remote lease is a compare-and-swap ownership record with a 60 s TTL:

- `LEASE_TTL_MS = 60_000` is written to `expires_ms` on acquire and renew.
- While an Egg is warm and S3 is enabled, the daemon renews the lease at most once every `LEASE_RENEW_MS = 20_000` using `PUT lease.json` with the stored ETag in `If-Match` and the same epoch.
- `ok` updates the local expiry to `now + 60 s`; `412`/`409` (CAS conflict) fences the Egg with reason `cas_conflict`; transient transport errors are ignored until the next renewal window.
- If the local wall clock reaches `expires_ms` before a renewal succeeds, the daemon fences the Egg with reason `ttl_expired`.
- Fencing logs `egg_lease_fenced` with `reason`, fails/closes connections for that Egg (`waiting_hatch` connections receive `503 {"error":"egg lease fenced"}`), closes pooled upstream sockets, kills the process (or asks the pool worker to hibernate the context), clears the slot, and increments `eggs_lease_fences_total`.

An operator no longer needs to manually clear a dead node's lease: once `expires_ms` passes, `checkPeerOwner` ignores the lease. Legacy lease JSON without `expires_ms` is treated as non-expiring (no automatic reclamation) until updated or deleted.

## Cross-Node Forwarding & Region Affinity

- If another active node owns the remote lease, the receiving daemon connects to the owner's advertised address and forwards the **original** request target unchanged, adding `X-Eggs-Forwarded: 1` and stripping any client `X-Eggs-Internal-Token`.
- The same HTTP streaming, WebSocket tunnel, and response-forwarding connection pipeline is used, including request body streaming. Framed non-WS/non-SSE peer HTTP requests reuse keep-alive sockets from `PeerPool` (`Connection: keep-alive`, `TCP_NODELAY`, stale-socket retry, idle sweep).
- If a request already carries `X-Eggs-Forwarded: 1` and the node again finds itself owned by a peer, it returns `508 {"error":"cross-node forwarding loop"}`.
- **Peer destination hardening**: the lease `addr` is parsed as `host:port` with strict host validation (1..128 chars, printable non-space, rejecting `/`, `@`, `?`, `#`, `\`). Before connecting, the host/port must pass `Config.isPeerAllowed`: when any `--allow-peer` entries are configured, an S3 lease owner must exactly match an `--allow-peer` host/port or a `--region-peer` target (region-peers are always implicitly allowed); when no allowlist is configured, any parseable peer is allowed. After resolution, forbidden IPs are rejected: IPv4 `0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3` (224.0.0.0–255.255.255.255); IPv6 `::`, `fe80::/10`, `ff00::/8`, and IPv4-mapped addresses checked recursively. Rejections return `502 {"error":"peer not allowed"}` or `502 {"error":"peer address forbidden"}`.
- `peer_forwards_total` increments once the peer address resolves and a socket is created (before the connect completes), and a `peer_forward` JSONL event is logged. Resolve/socket-init failures return `502`.
- **Region affinity**: for a cold Egg, a valid `X-Egg-Region` header (or `region=` query parameter) that differs from `--region` and matches a `--region-peer <region>=<host:port>` entry causes the daemon to forward the request to the Egg's active S3 lease owner if one exists and is allowed by `--allow-peer`, otherwise to the configured region peer. Warm Eggs always serve locally.

## Hibernation, Snapshot Push & Manifest Reset

1. Idle timeout (`in_flight == 0` for `--idle-ms`), a deploy reload flag, manual `POST /_eggs/hibernate/<id>`, LRU eviction (`--max-active-eggs`), graceful `SIGTERM` shutdown, or migration transitions the slot to `hibernating` and sends `POST /__eggs/hibernate` to the Egg (falling back to `SIGTERM` if the TCP request cannot be sent). In pool mode, the worker hibernates the per-Egg context; when S3 is enabled on `S3WorkerPool`, the slot stays `hibernating` until the async `.hibernate_push` finishes uploading `egg.db` and releasing `lease.json`.
2. `runtime/egg_boot.js` runs optional `onHibernate(ctx)`, `PRAGMA wal_checkpoint(TRUNCATE)`, `db.close()`, and exits `0` after 5 ms.
3. The daemon's 100 ms sweep calls `waitpid` for exited children (and on `SIGTERM`, `Server.destroy` polls up to `80 × 25 ms = 2 s` to flush warm Eggs and drain async S3 pushes/lease releases before exiting). For a clean exit (`exit 0`) while the slot is `hibernating`:
   - `hibernations_total` increments and `egg_hibernate` is logged.
   - The local lease is released (written as `state=hibernated`).
   - If S3 is enabled, `egg.db` is uploaded with `PUT /<bucket>/eggs/<app>/<id>/egg.db`. Files over `MAX_SNAPSHOT_BYTES` (32 MB) fail with `SnapshotTooLarge`; failures log `s3_push_error` but are not retried. `s3_pushes_total` increments for every attempt that reaches the upload call, including failures. A successful snapshot push with a non-zero epoch writes `snapshot.json` (`{"epoch":<snapshot_epoch>}`) and resets `manifest.json` to `{"base_epoch":<snapshot_epoch>,"wal_seq":0,"frame_count":0,"page_size":0}` so older WAL segments cannot be replayed on top of the new snapshot (marker/manifest write errors are ignored).
   - If S3 is enabled, `releaseRemoteLease` updates `lease.json` with `If-Match: <stored etag>` (when one exists) using the same epoch and:

     ```json
     {"epoch":2,"node":"node-1","addr":"10.0.0.11:8787","pid":0,"released_ms":123456999,"state":"hibernated"}
     ```

     Remote lease release errors are ignored.
4. If the process is still alive after `HIBERNATE_GRACE_MS` (2000 ms), the sweep sends `SIGKILL`. That exit is not a clean `exit 0` in `hibernating` state, so it is counted as a crash (`crashes_total`, `egg_crash`) and the S3 push / remote lease release path is not run. The local lease is still released during reaping.
5. Unexpected exits from a `warm` or `hatching` process are also counted as crashes and clear the slot.

Only `egg.db` is uploaded as a snapshot; SQLite `-wal` and `-shm` sidecar files are never uploaded directly. Periodic backups may upload extracted WAL deltas as separate segment objects (below).

## Periodic Backups: WAL Shipping or Snapshot

Periodic backups run only when S3 is enabled and `--backup-ms > 0`. For each `warm` Egg whose `now - last_backup_ms >= backup_interval_ms`:

1. If `snapshot_base_epoch != 0`, the daemon tries `shipWalDelta`:
   - Read local `<egg.db>-wal` (must be non-empty and ≤ 32 MB).
   - Inspect/validate its SQLite WAL header and frame checksums (`MAX_WAL_FRAMES = 4096`) and extract bytes after the previously shipped offset.
   - `PUT /<bucket>/eggs/<app>/<id>/wal/<base_epoch>/<seq>.wal` with `If-None-Match: *`.
   - Update `manifest.json` with `{"base_epoch":…,"wal_seq":<seq>,"frame_count":…,"page_size":…}`.
   - On success: update local `wal_seq`/`wal_offset`, increment `s3_backups_total`, and log `s3_wal_backup` with `seq`.
2. Otherwise (no base snapshot epoch, no new/invalid WAL frames, or any WAL/manifest PUT failure), the daemon falls back to a full snapshot: send fire-and-forget `POST /__eggs/checkpoint` (`PRAGMA wal_checkpoint(PASSIVE)`), upload `egg.db` via `pushSnapshot` (which also resets the manifest to `wal_seq: 0`), reset local `wal_seq`/`wal_offset`, increment `s3_backups_total`, and log `s3_backup` with `epoch`. On error, `s3_backup_error` is logged.

Because `egg.db` alone is uploaded on the full-snapshot path and `PASSIVE` does not guarantee the WAL is fully merged/truncated, the full-snapshot path remains best-effort; hibernation performs the full `TRUNCATE` checkpoint, and WAL shipping carries incremental changes without waiting for a checkpoint.

## Remote Alarm Replication & Discovery

When S3 is enabled, control-API alarm operations and discovery span nodes:

- `POST /_eggs/.../alarm/<id>?in_ms=N` writes `/<bucket>/eggs/<app>/<id>/alarm.json` with `{"app","id","fire_at_ms","region"}` (errors ignored); `DELETE` removes it.
- When a warm or newly-hatched Egg fires an alarm, its dispatch path deletes the remote `alarm.json` as well as local `alarm.txt`.
- After hatch completion, if no local `pending_alarm` exists, the daemon calls `pullRemoteAlarm` and upserts a found `fire_at_ms` into `AlarmTable`.
- Every `--alarm-scan-ms` (default 5000 ms), `sweepRemoteAlarms` sends `GET /<bucket>?list-type=2&prefix=eggs%2F` (ListObjectsV2), parses up to 32 `<Key>` entries of the exact form `eggs/<app>/<id>/alarm.json` with valid names, skips apps not registered locally, skips Eggs already resident or already in `AlarmTable`, and pulls `alarm.json` into the table. This allows another node to discover and fire a crashed node's alarm without an HTTP request first arriving.

When S3 is enabled, `alarm.json` is the single durable source of truth across nodes — `ctx.setAlarm()` writes `<egg_dir>/alarm.txt` as a local handoff that the 100 ms warm sweep, hibernation reap, and migration replicate to S3 `alarm.json` and delete locally, while control-API `POST /_eggs/.../alarm` skips writing local `alarm.txt`. S3 cold hatches (and `.owned_by_peer` redirects) delete any stale local `alarm.txt` so an alarm already fired by another node cannot double-fire after migration. S3 response parsing also decodes `Transfer-Encoding: chunked` (up to `65,536` chunks / `32 MB`) and enforces a `128`-header cap (`MAX_S3_HEADERS`) for real Cloudflare R2 and AWS S3 compatibility. See [Alarm Lifecycle](alarm-lifecycle.md) for sweep timing and delivery guarantees.

## Live Migration Endpoint

`POST /_eggs/migrate/<id>?to=<addr>&region=<region>` (and `/apps/<app>/...`) requires a warm Egg with `in_flight == 0`. It acquires a bounded migration-table entry (max 32), then flushes/releases the Egg: closes pooled upstream sockets, hibernates the process/context (waiting up to ~1 s in process mode), pushes the SQLite snapshot (with `snapshot.json` + manifest reset when S3 is enabled), and releases the remote lease. The `region` query value is echoed as `to_region`; `to` is parsed (up to 128 chars) but not used to initiate an outbound transfer. The next request directed at the target region (via `X-Egg-Region`/`region=` and a matching peer) can hatch the Egg from S3 state. Migration state movement therefore depends on shared S3 storage; without S3 the Egg is only hibernated locally. Peer destinations used for the follow-up request are subject to `--allow-peer` and forbidden-IP checks.

## Related

- [Sync State with S3](../how-to/sync-state-with-s3.md) — how to configure S3, backups, alarms, and multi-node flags.
- [Limits and Defaults](../reference/limits-and-defaults.md) — snapshot cap, keys, and timeouts.
- [Observability Reference](../reference/observability.md) — S3, lease-fence, and peer-forward metrics and events.
- [How `eggs` Works](how-eggs-works.md) — lifecycle overview.
