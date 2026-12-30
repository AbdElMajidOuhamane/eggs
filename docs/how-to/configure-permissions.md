---
title: Configure Permissions and Sandboxing
description: Scope outbound network access, secrets, resource caps, Linux sandboxing, zygotes, and pool isolation.
type: how-to
audience: competent users
---

# Configure Permissions and Sandboxing

This guide shows how to control what an Egg process can read, write, and reach over the network, how to run the Linux sandbox, and how zygote/pool modes change the isolation boundary.

**Prerequisites:** a working `eggs` daemon. See [Getting Started](../tutorials/getting-started.md).

## 1. Understand the Defaults

In the default `process` isolation mode, each Egg process is spawned with deny-by-default Fairyfly permissions:

```text
ff
  --allow-read=<egg_dir>,<entry_dir>,<boot_dir>
  --allow-write=<egg_dir>
  --allow-net=127.0.0.1:<port>[,<--allow-net scope>]
  --allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN
  --max-heap=<max_heap>
  --max-stack=<max_stack>
  --cpu-budget=<cpu_budget_ms>
  --max-log-bytes=<max_log_bytes>
  --max-connections=<max_connections>
  [--worker-heap=<worker_heap>]
  [--wall-timeout=<wall_timeout_ms>]
  [--deny-net=<hosts>]
  [--deny-private-net]
  [--simple-sandbox]   # Linux only, unless --no-sandbox
  <boot_js>
```

The child environment contains only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `EGG_INTERNAL_TOKEN`, `FF_WATCH_PARENT=<eggs_pid>`, and `PATH` (if present on the daemon). `stdin` is ignored; `stdout`/`stderr` are inherited from the daemon. `EGG_INTERNAL_TOKEN` is a random per-process 32-hex-character token used to authenticate daemon↔Egg internal endpoints; clients cannot supply it (the daemon strips `X-Eggs-Internal-Token` on forwards and blocks `/__eggs/*` via Egg routes).

By default, `<boot_js>` is the embedded process bootstrapper materialized to `<data_dir>/.runtime/egg_boot.js`, and `<boot_dir>` is `<data_dir>/.runtime` (the same directory holds the materialized `egg_pool_worker.js` in pool mode). If you override `--boot-js` or `--pool-boot-js`, that custom file's directory becomes `<boot_dir>` instead.

By default, Eggs can only bind/connect to their own loopback port (`127.0.0.1:<port>`).

## 2. Allow Outbound Network Access

To let an Egg call external APIs with `fetch(...)`, pass `--allow-net=<scopes>` when starting `eggs`:

```sh
eggs --entry my_egg.js --allow-net=api.example.com:443 --deny-private-net
```

`--allow-net` scopes are appended to the single `--allow-net=127.0.0.1:<port>,<scopes>` argument. Add `--deny-private-net` to block private network ranges while still allowing the declared scopes, or `--deny-net <hosts>` to forward `--deny-net=<hosts>` to every Egg/worker process.

For agent-to-agent delegation over the daemon's own loopback, include the daemon address:

```sh
eggs --entry agent.js --allow-net api.openai.com:443,127.0.0.1:8787
```

**Success check:** an Egg whose `fetch` target is not listed in `--allow-net` fails inside the Egg; adding the target scope lets the request through.

## 3. Keep Secrets Out of Egg Environments

The `--allow-env` allowlist is fixed to the `EGG_*` variables above; arbitrary host environment variables (such as `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of Egg code:

- Route outbound LLM/API calls through a local proxy or gateway that you allow via `--allow-net`, or
- Pass scoped per-request tokens in headers from your caller.

See [AI Agent Architecture](../explanation/ai-agent-architecture.md#secrets-and-environment-isolation) for the rationale.

## 4. Enable or Disable Linux Sandboxing

On Linux, `eggs` passes Fairyfly's `--simple-sandbox` (Landlock LSM + seccomp-bpf) by default. `--no-sandbox` disables it. On non-Linux hosts, `--simple-sandbox` is never passed; permission flags and resource caps are still used.

In Docker, the default seccomp profile can block `io_uring_setup`. Run with the provided profile so `io_uring` and Landlock/seccomp-bpf both work:

```sh
docker run --rm --security-opt seccomp=seccomp-iouring.json ...
```

Alternatively, use the Linux `epoll` release archive (`eggs-linux-<arch>-epoll.tar.gz`) or build with `-Dio_uring=false`. There is no runtime fallback: if an `io_uring` build is rejected by the kernel or sandbox, `eggs` prints `eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll` and exits.

## 5. Tune Resource Caps

Pass-through flags control per-Egg limits: `--max-heap`, `--worker-heap` (optional worker heap), `--max-stack`, `--cpu-budget`, `--wall-timeout` (per-request wall-clock timeout, `0` disables, max 3600000 ms), `--max-log-bytes`, and `--max-connections`. See [API & CLI Reference](../reference/api-and-cli.md#cli-flags-eggs) for defaults and validation rules.

## 6. Understand Zygote and Pool Isolation Scopes

Two optional modes trade some process isolation for faster hatches or lower memory:

- **Standby zygotes (`--zygote-pool <n>`, process mode):** `eggs` pre-spawns up to `<n>` (max 32) pending `ff` processes per app (64 total across the node). Standby processes are launched with `--allow-env=EGG_STANDBY,EGG_PORT,EGG_ENTRY,EGG_INTERNAL_TOKEN,FF_READY_FD,FF_WATCH_PARENT` and `--allow-read`/`--allow-write` scoped to the **app's eggs directory** so they can later be activated for any Egg in that app. Activation opens only the target Egg's DB after the daemon sends the validated `/__eggs/activate` request. The startup banner shows `scope per-app eggs directory`.
- **Pool isolation (`--isolation=pool --pool-workers <n>`):** Eggs are multiplexed into up to 16 shared `ff` worker processes (hash of app+Egg ID modulo `--pool-workers`, max 64 contexts per worker in `runtime/egg_pool_worker.js`). Each Egg still has its own SQLite DB/`ctx`/lease and is isolated at the application data level, but multiple Eggs share one process address space and module globals. Sandbox flags are applied per worker, and read/write permission covers the app's eggs directory. Pool mode is opt-in; use the default `process` mode when untrusted tenants require OS process isolation. Note that the pool worker does not wire `mod.websocket`, so inbound WebSocket apps need process isolation.

See [Architecture](../../ARCHITECTURE.md) for the exact argv/env for both modes.

## 7. Protect the Control API

Control routes (`/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, `/_eggs/hibernate/*`, `/_eggs/apps/*/hibernate/*`, `/_eggs/alarm/*`, `/_eggs/apps/*/alarm/*`, `/_eggs/migrate/*`, `/_eggs/apps/*/migrate/*`) are protected as follows:

- **With `--admin-token <secret>`:** every protected route requires `Authorization: Bearer <secret>`. Missing/wrong credentials return `401 {"error":"unauthorized"}`. `GET /_eggs/health` stays public.
- **Without `--admin-token`:** every protected route — including read-only stats, metrics, and list — is allowed only when the daemon is bound to loopback (`127.0.0.1`, `localhost`, or `::1`) and the request has no non-empty `Origin` header and no `Sec-Fetch-Site: cross-site`. Otherwise it returns `403` (`admin token required on non-loopback host` or `cross-origin control request blocked`). Any non-empty `Origin` is rejected, not only cross-origin values.

```sh
eggs --host 0.0.0.0 --port 8787 --entry app.js --admin-token "$EGGS_ADMIN_TOKEN"

curl -s -H "Authorization: Bearer $EGGS_ADMIN_TOKEN" \
  http://127.0.0.1:8787/_eggs/stats
```

Egg routes (`/eggs/...`, `/apps/...`, `X-Egg-Id`) are not protected by `--admin-token`; restrict them at your reverse proxy if they should not be public. Internal `/__eggs/*` routes are not reachable through Egg routes and require a per-process token that clients cannot supply (client `X-Eggs-Internal-Token` headers are stripped, and internal paths are blocked after percent-decoding, leading-slash collapsing, and case-folding). See [API & CLI Reference](../reference/api-and-cli.md#authentication).

**Success check:** without `--admin-token`, `curl` to `/_eggs/stats` from local loopback succeeds, while the same request with `Origin: https://example.com` returns `403`; with `--admin-token`, requests without the bearer token return `401`.

## 8. Bound Stored Eggs per App

Use `--max-stored-eggs <n>` to cap how many Egg directories each app may keep under `<data_dir>/eggs` (for `default`) or `<data_dir>/apps/<app>/eggs` (named apps):

```sh
eggs --entry app.js --max-stored-eggs 1000
```

- `0` (the default) means unlimited.
- The check runs before hatching in process, zygote, and pool modes. If the target Egg directory already exists, access is always allowed; otherwise `eggs` counts directories in that app's `eggs/` directory and returns `507 {"error":"max stored eggs quota exceeded"}` once the count reaches the cap.
- Only directories are counted (including stale directories from old Egg IDs), and the check is a non-atomic directory scan, so concurrent hatches can briefly exceed the cap.

**Success check:** with `--max-stored-eggs 2`, two distinct Egg IDs hatch normally, repeat requests to those IDs succeed, and a third ID returns `507`.

## 9. Restrict Peer Forwarding

When S3 leases or region affinity forward a request to another node, `eggs` normally allows any parseable peer destination. Add repeatable `--allow-peer <host:port>` flags (up to 16) to restrict that:

```sh
eggs \
  --s3-endpoint https://... --s3-bucket eggs-state \
  --node-id node-1 --region us-east \
  --region-peer eu-west=10.0.0.12:8787 \
  --allow-peer 10.0.0.11:8787
```

- If any `--allow-peer` entries are configured, the exact peer host and port must match an `--allow-peer` entry or a configured `--region-peer` target (region peers are implicitly allowed). The match is on the exact configured host string/port, not a resolved IP.
- Regardless of the allowlist, forbidden IP ranges are always rejected after DNS resolution: IPv4 `0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3` (224–255), IPv6 `::`, `fe80::/10`, `ff00::/8`, and IPv4-mapped addresses whose embedded IPv4 is forbidden.
- Lease `addr` values must parse as `host:port` with a valid host (1..128 printable non-space chars, no `/`, `@`, `?`, `#`, or `\`).
- Rejections return `502 {"error":"peer not allowed"}` or `502 {"error":"peer address forbidden"}`.

**Success check:** forwarding to an S3 lease owner whose exact `host:port` is in `--allow-peer` succeeds; if that owner is neither in `--allow-peer` nor a `--region-peer` target, the same forward fails with `502 {"error":"peer not allowed"}`.

## 10. Know the Built-in HTTP Hardening

`eggs` rejects malformed/untrusted HTTP early and keeps internal routes unreachable:

- Invalid methods, absolute-form targets (`http://...`), control/non-ASCII/non-printable characters, raw or percent-encoded `..` traversal, malformed percent escapes, duplicate `Content-Length`, and any `Transfer-Encoding` header return `400`.
- Egg routes whose forwarded path normalizes to `/__eggs` or `/__eggs/*` (percent-decoded, repeated leading slashes collapsed, case-insensitive) return `404`. `X-Eggs-Internal-Token` is always stripped from forwarded requests.
- Direct replies that would leave unread body bytes or trailing pipelined bytes on the socket send `Connection: close`; early parse errors (`400`/`413`/`431`) always close the connection.
- Upstream keep-alive sockets are only pooled/reused for framed `Content-Length` responses from the same live Egg slot generation, and a stale pooled socket is retried once on a fresh connection before any response bytes arrive.

Exact rules, status codes, and limits are in the [API & CLI Reference](../reference/api-and-cli.md#http-request-validation) and [Limits and Defaults](../reference/limits-and-defaults.md).

## Related

- [API & CLI Reference](../reference/api-and-cli.md) — full flag table.
- [Egg Runtime API](../reference/egg-runtime-api.md) — the `EGG_*` context values and pool/zygote runtime notes.
- [How `eggs` Works](../explanation/how-eggs-works.md) — process-level isolation model.
- [Troubleshooting](troubleshoot.md) — permission and startup failures.
