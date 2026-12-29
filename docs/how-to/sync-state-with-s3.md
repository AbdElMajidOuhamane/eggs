---
title: Sync State with S3
description: Configure S3, R2, or MinIO snapshot/WAL sync, alarms, leases, and multi-node forwarding.
type: how-to
audience: competent users
---

# Sync State with S3

This guide shows how to enable remote SQLite snapshot/WAL sync and leases so Egg state survives across nodes and a load balancer can forward requests to the node that owns an Egg.

**Prerequisites:** an S3-compatible bucket (S3, Cloudflare R2, MinIO) and network access from every `eggs` node.

## 1. Enable S3

S3 features activate only when **both** `--s3-endpoint` and `--s3-bucket` are set. The endpoint must start with `http://` or `https://`; only `host[:port]` is parsed (any URL path after the host is ignored), and DNS hostnames are supported for `--s3-endpoint`, `--advertise-addr`, `--region-peer`, and `--allow-peer` (resolved via `storage.resolveHostPort`). Requests use path-style URLs and are sent with `Host`, `x-amz-date`, and `x-amz-content-sha256` headers. S3 I/O runs asynchronously on `S3WorkerPool` (4 worker threads, bounded `RingQueue`, `xev.Async` wakeup) so cold hatches, renewals, backups, hibernation pushes, and remote alarm scans never stall warm HTTP/WS traffic.

AWS SigV4 signing is added only when **both** `--s3-access-key` and `--s3-secret-key` are set. For `https://` endpoints, CA certificates are loaded unless `--s3-insecure-tls` is passed, which disables certificate verification. When `--node-id` is omitted while S3 is enabled, a random `node-<8 hex chars>` ID is generated so nodes do not collide.

```sh
eggs \
  --entry app.js \
  --s3-endpoint https://your-account.r2.cloudflarestorage.com \
  --s3-bucket eggs-state \
  --s3-region auto \
  --s3-access-key "$R2_ACCESS_KEY" \
  --s3-secret-key "$R2_SECRET_KEY" \
  --backup-ms 5000 \
  --node-id node-1 \
  --region us-east \
  --region-peer eu-west=10.0.0.12:8787 \
  --advertise-addr 10.0.0.11:8787
```

**Success check:** hatching an Egg acquires `/<bucket>/eggs/<app>/<id>/lease.json` (with `region` and `expires_ms`) and, on hibernation, uploads `/<bucket>/eggs/<app>/<id>/egg.db`, writes `snapshot.json`, and resets `manifest.json`.

## 2. Enable Periodic Backups (WAL shipping + snapshots)

Set `--backup-ms > 0` to back up warm Eggs periodically:

```sh
eggs --entry app.js --s3-endpoint ... --s3-bucket ... --backup-ms 5000
```

Each backup first tries to ship an incremental SQLite WAL delta:

1. Reads `<egg_dir>/egg.db-wal`, validates SQLite WAL header/frame checksums, and extracts bytes since the last shipped offset.
2. Uploads `/<bucket>/eggs/<app>/<id>/wal/<base_epoch>/<seq>.wal` with `If-None-Match: *`.
3. Updates `/<bucket>/eggs/<app>/<id>/manifest.json` (`base_epoch`, `wal_seq`, `frame_count`, `page_size`).

If no base snapshot epoch is known yet or WAL shipping fails, `eggs` falls back to sending `POST /__eggs/checkpoint` (PASSIVE WAL checkpoint) and uploading a full `egg.db` snapshot, which writes `snapshot.json` (`{"epoch":N}`) and resets the manifest to `wal_seq: 0`. Cold hatches pull `egg.db` and `snapshot.json`, then replay/validate any WAL segments referenced by the manifest (skipping the WAL tail if the manifest epoch is older than the snapshot or not older than the current lease epoch, fetching at most `MAX_WAL_SEGMENTS = 128` segments, and capping accumulated segment bytes at 32 MB).

On the full-snapshot path, because only `egg.db` is uploaded and `PASSIVE` does not guarantee the WAL is fully merged, periodic full backups are best-effort; normal hibernation performs the full `TRUNCATE` checkpoint, and WAL deltas avoid that wait when available.

## 3. Run Multiple Nodes

Set `--node-id` and `--advertise-addr` on every node (or let S3 mode generate a node ID). The advertised address is stored in remote leases and must be reachable by peers in `host:port` form.

- **Lease TTL and fencing:** leases carry `expires_ms` (`LEASE_TTL_MS = 60 s`). Warm Eggs renew every `LEASE_RENEW_MS = 20 s` using `If-Match`. A `412`/`409` CAS conflict or expired TTL fences the Egg (`egg_lease_fenced`, `eggs_lease_fences_total`) and clears its slot. Expired leases are ignored by peer-owner checks, so a dead node's lease can be taken over after TTL expiry.
- **Forwarding:** requests hitting a node that does not own the active lease are transparently forwarded to the peer at the advertised address, reusing keep-alive TCP sockets via `PeerPool` (`TCP_NODELAY`, stale-socket retry, idle sweep). On graceful `SIGTERM`, warm Eggs hibernate, upload snapshots to S3, and release leases before exit so peers can take over immediately without waiting for TTL expiry. See [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md#cross-node-forwarding--region-affinity) for forwarding and loop protection.
- **Region affinity:** configure `--region <name>` on each node and repeat `--region-peer <region>=<host:port>` (max 16). Cold requests carrying `X-Egg-Region: <region>` (or `region=<region>` in the query) are forwarded to that region's peer (or the Egg's active lease owner).
- **Live migration:** `POST /_eggs/migrate/<id>?region=<target-region>` (or `/apps/<app>/migrate/<id>`) flushes the warm idle Egg, pushes its snapshot, and releases its lease so a node in the target region can hatch it on the next request. `to=<addr>` is parsed but currently not used for outbound transfer; shared S3 state is what moves the Egg.
- **Remote alarms:** control-API alarm set/delete also write/remove `alarm.json`; `--alarm-scan-ms` (default 5000, `0` disables) runs a `ListObjectsV2` scan (`prefix=eggs/`) so another node can discover and fire a crashed node's pending alarm. `region` is stored in the alarm object. Remote alarms for apps not registered on the scanning node are skipped.
- **Restrict peer forwarding:** configure repeatable `--allow-peer <host:port>` flags (max 16) to allowlist peer forward destinations. When any `--allow-peer` entry is present, S3 lease owners and region-affinity forwards must match an allowlisted host/port or a `--region-peer` target; region peers are implicitly allowed. Even with an allowlist, forbidden peer IP ranges (`0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3`, `::`, `fe80::/10`, `ff00::/8`, and IPv4-mapped equivalents) are rejected with `502 {"error":"peer address forbidden"}`, while non-allowlisted destinations return `502 {"error":"peer not allowed"}`. Lease `addr` values must also parse as a valid `host:port` (no spaces/control chars, `/`, `@`, `?`, `#`, or `\`).

```sh
eggs \
  --s3-endpoint ... --s3-bucket eggs-state \
  --region us-east \
  --region-peer eu-west=10.0.0.12:8787 \
  --allow-peer 10.0.0.13:8787
```

In this example `eu-west` (`10.0.0.12:8787`) is implicitly allowed as a region peer, while `10.0.0.13:8787` is an additional allowed S3 lease-owner address.

## 4. Monitor Sync

Watch the S3, lease, and forwarding counters in [Prometheus metrics](../reference/observability.md#prometheus-metrics-get-_eggsmetrics): `eggs_s3_pulls_total`, `eggs_s3_pushes_total`, `eggs_s3_backups_total`, `eggs_peer_forwards_total`, and `eggs_lease_fences_total` (plus `s3_wal_backup`, `s3_backup`, `s3_backup_error`, `s3_push_error`, `egg_lease_fenced`, and `peer_forward` log events). Remote keys always include the app name, including `default`:

| Object | Key |
|---|---|
| Remote lease | `/<bucket>/eggs/<app>/<id>/lease.json` |
| SQLite snapshot | `/<bucket>/eggs/<app>/<id>/egg.db` |
| Snapshot epoch marker | `/<bucket>/eggs/<app>/<id>/snapshot.json` |
| WAL manifest | `/<bucket>/eggs/<app>/<id>/manifest.json` |
| WAL segment | `/<bucket>/eggs/<app>/<id>/wal/<base_epoch>/<seq>.wal` |
| Remote alarm | `/<bucket>/eggs/<app>/<id>/alarm.json` |

## Caveats

- Local `ctx.setAlarm` writes `alarm.txt` only; S3 `alarm.json` replication is driven by the control API, and remote discovery scans are bounded (32 keys per scan) and skip unknown apps. See [Alarm Lifecycle](../explanation/alarm-lifecycle.md#persistence-s3-replication-and-cancellation).
- Files over 32 MB fail snapshot upload with `SnapshotTooLarge`; post-hibernate push failures are logged as `s3_push_error` and not retried. `egg.db-wal`/`-shm` are never uploaded directly; only extracted WAL segments + manifest are. Snapshot pulls cap accumulated WAL bytes at 32 MB and segment replay at `MAX_WAL_SEGMENTS = 128`.
- S3 conditional headers are validated: ETags longer than 128 bytes or containing non-printable/space characters are rejected/ignored. S3 connects use a 10 s connect timeout plus 10 s send/receive timeouts.
- A lease with an expired `expires_ms` is ignored and can be taken over; legacy `lease.json` objects that omit `expires_ms` have no TTL and can still block hatching until manually updated/deleted. See [Troubleshooting](troubleshoot.md#s3-r2-and-minio-issues).
- If a remote lease was acquired during hatch and snapshot pull/spawn then fails, the error path returns `500` without releasing the lease; new leases expire after `LEASE_TTL_MS` (60 s), but operators should be aware of the temporary stale window.
- Peer forwarding from lease owners or region peers is subject to `--allow-peer` and always rejects forbidden IP ranges. See [Configure Permissions and Sandboxing](configure-permissions.md#9-restrict-peer-forwarding).

## Related

- [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md) — hatch, lease TTL, WAL, forwarding, and hibernate flows.
- [Limits and Defaults](../reference/limits-and-defaults.md#timeouts-and-intervals) — snapshot cap, keys, timeouts, and lease constants.
- [Observe and Monitor](observe-and-monitor.md) — log events and metrics for sync.
