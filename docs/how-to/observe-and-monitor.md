---
title: Observe and Monitor
description: Configure daemon logs, scrape Prometheus metrics, and inspect stats and live Eggs.
type: how-to
audience: competent users
---

# Observe and Monitor

This guide shows how to configure `eggs` logging, scrape its Prometheus metrics, and inspect stats and live Egg state. For complete field tables, see the [Observability reference](../reference/observability.md).

**Prerequisites:** a running `eggs` daemon. If `--admin-token` is set, include `Authorization: Bearer <secret>` on control routes (`/_eggs/stats`, `/metrics`, `/list`, `/deploy`, hibernate, alarm, and migrate). Without `--admin-token`, those protected routes (including stats, metrics, and list) only work when bound to loopback and reject any non-empty `Origin`/cross-site request with `403`.

## 1. Configure Log Output

By default (`--log-format=auto`), `eggs` renders a compact startup card and aligned color-coded lifecycle lines when `stderr` is an interactive TTY (respecting `NO_COLOR` and `TERM=dumb`), and emits machine-readable JSONL when piped or redirected. Use `--log-format=json` to force JSONL or `--log-format=pretty` to force pretty output.

```sh
eggs --entry app.js --log-format=json 2> eggs.jsonl
```

Each JSONL line looks like:

```json
{"ts":1766000000000,"node":"node-1","event":"egg_hatch","app":"default","egg":"alpha","port":19000,"pid":1234,"epoch":1}
```

**Success check:** new lifecycle events appear as JSON objects on `stderr`. In pretty TTY mode, lifecycle events render as aligned lines with badges such as `HATCH`, `HIBERNATE`, `DEPLOY`, `FORWARD`, `CRASH`, and `ERROR`; the startup card shows the backend/sandbox, `listen`, `apps`, `state`, optional `scope` line, and `auth` status.

## 2. Scrape Prometheus Metrics

Metrics are served at `GET /_eggs/metrics` with `Content-Type: text/plain; version=0.0.4; charset=utf-8`:

```sh
curl -s -H "Authorization: Bearer $EGGS_ADMIN_TOKEN" \
  http://127.0.0.1:8787/_eggs/metrics
```

Point your Prometheus scrape config at `/_eggs/metrics` on the daemon. See the [metrics reference](../reference/observability.md#prometheus-metrics-get-_eggsmetrics) for all 18 metric names and their semantics, including the newer eviction, zygote-claim, lease-fencing, and upstream-pool counters.

**Success check:** `eggs_requests_total` increases after requests.

## 3. Read Stats JSON

`GET /_eggs/stats` returns the core counters plus capacity fields and total connections/alarms:

```sh
curl -s -H "Authorization: Bearer $EGGS_ADMIN_TOKEN" \
  http://127.0.0.1:8787/_eggs/stats
```

See [Stats JSON](../reference/observability.md#stats-json-get-_eggsstats) for all fields. Note that stats JSON does not include the newer eviction/zygote/fencing/upstream-pool counters; use `/_eggs/metrics` for those.

## 4. Inspect Live Eggs

`GET /_eggs/list` returns every non-free slot, including `hatching` and still-exiting `hibernating` slots:

```sh
curl -s -H "Authorization: Bearer $EGGS_ADMIN_TOKEN" \
  http://127.0.0.1:8787/_eggs/list
```

Each entry includes `app`, `id`, `state`, `port`, `pid`, `epoch`, and `in_flight`. See [Inspecting Live Eggs](../reference/observability.md#inspecting-live-eggs-get-_eggslist) for field meanings (including pool-worker/zygote ports and parked WS/SSE `in_flight` behavior).

## 5. Watch Deployments, Workers, and S3 Sync

- Deployment reloads invalidate standby zygotes/pool workers, emit `app_deploy` events, and increment `eggs_deploys_total`.
- Standby zygote activations emit `egg_zygote_claim` and increment `eggs_zygote_claims_total`; `--max-active-eggs` LRU evictions increment `eggs_evictions_total`.
- Upstream keep-alive socket reuse hits/misses increment `eggs_upstream_pool_hits_total` / `eggs_upstream_pool_misses_total`.
- S3 pull/push/backup activity emits `s3_push_error`, `s3_wal_backup`, `s3_backup`, and `s3_backup_error` events and increments the matching counters.
- Lease TTL expiry/CAS loss emits `egg_lease_fenced` with `reason` and increments `eggs_lease_fences_total`.
- Peer forwarding emits `peer_forward` events and increments `eggs_peer_forwards_total`.

## Related

- [Observability Reference](../reference/observability.md) — auth scope, event fields, metrics, stats, and list semantics.
- [API & CLI Reference](../reference/api-and-cli.md) — control route auth and status codes.
- [Deploy New Code](deploy-new-code.md) — rolling reload behavior.
- [Sync State with S3](sync-state-with-s3.md) — S3 sync setup.
