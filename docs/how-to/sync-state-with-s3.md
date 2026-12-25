---
title: Sync State with S3
description: Configure S3, R2, or MinIO snapshot sync and leases for durable state and multi-node forwarding.
type: how-to
audience: competent users
---

# Sync State with S3

This guide shows how to enable remote SQLite snapshot sync and leases so Egg state survives across nodes and a load balancer can forward requests to the node that owns an Egg.

**Prerequisites:** an S3-compatible bucket (S3, Cloudflare R2, MinIO) and network access from every `eggs` node.

## 1. Enable S3

S3 features activate only when **both** `--s3-endpoint` and `--s3-bucket` are set. The endpoint must start with `http://` or `https://`; only `host[:port]` is parsed (any URL path after the host is ignored). Requests use path-style URLs and are sent with `Host`, `x-amz-date`, and `x-amz-content-sha256` headers.

AWS SigV4 signing is added only when **both** `--s3-access-key` and `--s3-secret-key` are set. For `https://` endpoints, CA certificates are loaded unless `--s3-insecure-tls` is passed, which disables certificate verification.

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
  --advertise-addr 10.0.0.11:8787
```

**Success check:** hatching an Egg pulls/creates `/<bucket>/eggs/<app>/<id>/lease.json` and, on hibernation, uploads `/<bucket>/eggs/<app>/<id>/egg.db`.

## 2. Enable Periodic Backups

Set `--backup-ms > 0` to snapshot warm Eggs periodically:

```sh
eggs --entry app.js --s3-endpoint ... --s3-bucket ... --backup-ms 5000
```

The daemon sends `POST /__eggs/checkpoint` (PASSIVE WAL checkpoint) and then uploads `egg.db`. Because only `egg.db` is uploaded and `PASSIVE` does not guarantee the WAL is fully merged, periodic backups are best-effort; normal hibernation performs the full `TRUNCATE` checkpoint.

## 3. Run Multiple Nodes

Set `--node-id` and `--advertise-addr` on every node. The advertised address is stored in remote leases and must be reachable by peers in `host:port` form.

Requests hitting a node that does not own the active lease are transparently forwarded to the peer at the advertised address. See [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md#cross-node-forwarding) for the forwarding rules and loop protection.

## 4. Monitor Sync

Watch `eggs_s3_pulls_total`, `eggs_s3_pushes_total`, `eggs_s3_backups_total`, and `eggs_peer_forwards_total` in [Prometheus metrics](../reference/observability.md#prometheus-metrics-get-_eggsmetrics). Remote keys always include the app name, including `default`:

| Object | Key |
|---|---|
| Remote lease | `/<bucket>/eggs/<app>/<id>/lease.json` |
| SQLite snapshot | `/<bucket>/eggs/<app>/<id>/egg.db` |

## Caveats

- Alarms are not replicated to S3.
- Files over 32 MB fail snapshot upload with `SnapshotTooLarge`; post-hibernate push failures are logged as `s3_push_error` and not retried.
- A stale `active` lease blocks hatching; there is no lease TTL or automatic reclamation. See [Troubleshooting](troubleshoot.md#s3-r2-and-minio-issues).

## Related

- [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md) — hatch, forward, and hibernate flows.
- [Limits and Defaults](../reference/limits-and-defaults.md#capacity-limits) — snapshot cap, timeouts, and buffer sizes.
- [Observe and Monitor](observe-and-monitor.md) — log events and metrics for sync.
