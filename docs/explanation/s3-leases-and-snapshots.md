---
title: S3 Leases and Snapshots
description: Understand hatch leases, cross-node forwarding, post-hibernate snapshots, and periodic backups.
type: explanation
---

# S3 Leases and Snapshots

When several `eggs` nodes share an S3-compatible bucket, they need two things: a way to decide **which node owns a given Egg** at any moment, and a way to move that Egg's SQLite state between nodes across hibernations. `eggs` solves both with conditional remote leases and `egg.db` snapshots.

S3 features activate only when **both** `--s3-endpoint` and `--s3-bucket` are set. The endpoint must start with `http://` or `https://`; only `host[:port]` is parsed (any URL path after the host is ignored). Requests use path-style URLs and are sent with `Host`, `x-amz-date`, and `x-amz-content-sha256` headers. AWS SigV4 signing is added only when **both** `--s3-access-key` and `--s3-secret-key` are set. For `https://` endpoints, CA certificates are loaded unless `--s3-insecure-tls` is passed, which disables certificate verification.

For setup steps, see [Sync State with S3](../how-to/sync-state-with-s3.md). For keys, see [Remote Object Keys](../reference/limits-and-defaults.md#remote-object-keys).

## Hatch Flow (Pre-Spawn)

When a request or due alarm needs a cold Egg:

1. **Create local directory**: `<data_dir>/eggs/<id>/` for `default`, or `<data_dir>/apps/<app>/eggs/<id>/`.
2. **Acquire remote lease** (`GET` then conditional `PUT`):
   - `GET /<bucket>/eggs/<app>/<id>/lease.json`.
   - If `200` and the JSON has `"state":"active"` with a different `"node"` and a parseable `"addr"`, the daemon treats that node as the owner. It clears the local slot and transparently forwards the request/WebSocket to the peer instead of spawning (see [Cross-Node Forwarding](#cross-node-forwarding)).
   - Otherwise `404` is treated as epoch `0`; `200` uses the existing epoch and ETag. Other non-`200`/`404` statuses fail the hatch with `500`.
   - `PUT` the incremented epoch using this compact JSON payload:

     ```json
     {"epoch":2,"node":"node-1","addr":"10.0.0.11:8787","pid":1234,"acquired_ms":123456789,"state":"active"}
     ```

     The `PUT` includes `If-None-Match: *` when there was no previous ETag (a `404`, or a `200` without an `ETag` header), or `If-Match: <etag>` when the previous `GET` returned an ETag.
   - On `412` or `409`, the daemon re-`GET`s `lease.json`: if another peer now owns it, it forwards to that peer; otherwise the hatch fails with `409 {"error":"remote lease conflict"}`.
3. **Pull snapshot**: `GET /<bucket>/eggs/<app>/<id>/egg.db`. A `404` means no snapshot exists; a `2xx` body is written to `<egg_db>.tmp` and renamed over `egg.db`. Non-`2xx`/`404` errors fail the hatch with `500`. Successful pulls increment `s3_pulls_total`.
4. **Spawn `ff`** with the bootstrapper and permission/cap flags (see [Configure Permissions and Sandboxing](../how-to/configure-permissions.md)).
5. **Write local lease** `<egg_dir>/lease.txt` with the local monotonic epoch/pid (`acquireLease`). With S3 enabled, the epoch reported in `/_eggs/list` and logs is the remote lease epoch; without S3 it is the local lease epoch.

The `addr` stored in the remote lease comes from `--advertise-addr`, or defaults to `<--host>:<--port>`. It must be reachable by peer nodes and use the `host:port` form (the peer parser splits on the last `:`).

## Cross-Node Forwarding

- If another active node owns the remote lease, the receiving daemon connects to the owner's advertised address and forwards the **original** request target unchanged, adding `X-Eggs-Forwarded: 1`.
- The same HTTP streaming, WebSocket tunnel, and response-forwarding connection pipeline is used, including request body streaming.
- If a request already carries `X-Eggs-Forwarded: 1` and the node again finds itself owned by a peer, it returns `508 {"error":"cross-node forwarding loop"}`.
- `peer_forwards_total` increments once the peer address resolves and a socket is created (before the connect completes), and a `peer_forward` JSONL event is logged. Resolve/socket-init failures return `502`.

## Hibernation & Post-Exit Push

1. Idle timeout (`in_flight == 0` for `--idle-ms`), a deploy reload flag, or manual `POST /_eggs/hibernate/<id>` transitions the slot to `hibernating` and sends `POST /__eggs/hibernate` to the Egg (falling back to `SIGTERM` if the TCP request cannot be sent).
2. `runtime/egg_boot.js` runs optional `onHibernate(ctx)`, `PRAGMA wal_checkpoint(TRUNCATE)`, `db.close()`, and exits `0` after 5 ms.
3. The daemon's 100 ms sweep calls `waitpid` for exited children. For a clean exit (`exit 0`) while the slot is `hibernating`:
   - `hibernations_total` increments and `egg_hibernate` is logged.
   - The local lease is released (written as `state=hibernated`).
   - If S3 is enabled, `egg.db` is uploaded with `PUT /<bucket>/eggs/<app>/<id>/egg.db`. Files over `MAX_SNAPSHOT_BYTES` (32 MB) fail with `SnapshotTooLarge`; failures log `s3_push_error` but are not retried. `s3_pushes_total` increments for every attempt that reaches the upload call, including failures.
   - If S3 is enabled, `releaseRemoteLease` updates `lease.json` with `If-Match: <stored etag>` (when one exists) using the same epoch and:

     ```json
     {"epoch":2,"node":"node-1","addr":"10.0.0.11:8787","pid":0,"released_ms":123456999,"state":"hibernated"}
     ```

     Remote lease release errors are ignored.
4. If the process is still alive after `HIBERNATE_GRACE_MS` (2000 ms), the sweep sends `SIGKILL`. That exit is not a clean `exit 0` in `hibernating` state, so it is counted as a crash (`crashes_total`, `egg_crash`) and the S3 push / remote lease release path is not run. The local lease is still released during reaping.
5. Unexpected exits from a `warm` or `hatching` process are also counted as crashes and clear the slot.

Only `egg.db` is uploaded; SQLite `-wal` and `-shm` sidecar files are never uploaded.

## Periodic Checkpoint Backup (`--backup-ms`)

Periodic backups run only when S3 is enabled and `--backup-ms > 0`. For each `warm` Egg whose `now - last_backup_ms >= backup_interval_ms` (and which is not being hibernated that sweep):

1. The daemon updates `last_backup_ms` and sends `POST /__eggs/checkpoint` (fire-and-forget).
2. The bootstrapper runs `PRAGMA wal_checkpoint(PASSIVE)` and responds.
3. The daemon immediately uploads `egg.db` with `PUT`.
4. If `pushSnapshot` returns without error (including a silent no-op if `egg.db` does not exist locally), `s3_backups_total` increments and `s3_backup` is logged. On error, `s3_backup_error` is logged.

Because the upload is of `egg.db` only and `PASSIVE` does not guarantee the WAL is fully merged/truncated, this is a best-effort periodic snapshot rather than a full WAL archive. Normal hibernation performs the full `TRUNCATE` checkpoint.

## Why There Is No Lease TTL

The lease is a compare-and-swap ownership record, not a heartbeat. If a node dies while holding an `active` lease, requests keep forwarding to its old address until an operator updates or deletes `lease.json`. This avoids split-brain ownership at the cost of requiring manual recovery for dead nodes — see [Troubleshooting](../how-to/troubleshoot.md#s3-r2-and-minio-issues).

## Related

- [Sync State with S3](../how-to/sync-state-with-s3.md) — how to configure S3, backups, and multi-node flags.
- [Limits and Defaults](../reference/limits-and-defaults.md) — snapshot cap, keys, and timeouts.
- [Observability Reference](../reference/observability.md) — S3 and peer-forward metrics and events.
- [How `eggs` Works](how-eggs-works.md) — lifecycle overview.
