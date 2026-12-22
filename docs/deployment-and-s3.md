# Deployment & S3 Sync

## Reverse Proxy (TLS & WebSockets)

`eggs` binds to `127.0.0.1:8787` by default and speaks plain HTTP/1.1 plus raw WebSocket upgrade tunnels. In production, place **Caddy** or **Nginx** in front for TLS termination.

### Caddy

```caddyfile
eggs.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

Caddy forwards `Upgrade`/`Connection` headers for WebSocket upgrades automatically.

### Nginx

```nginx
server {
    listen 443 ssl http2;
    server_name eggs.example.com;

    location / {
        proxy_pass http://127.0.0.1:8787;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }
}
```

If `--admin-token` is set, `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernation, and alarm control routes require `Authorization: Bearer <secret>`. `/_eggs/health` remains public.

---

## Linux Security & Sandboxing

On Linux, `eggs` passes Fairyfly's `--simple-sandbox` by default (Landlock LSM + seccomp-bpf). `--no-sandbox` disables it. On non-Linux hosts, `--simple-sandbox` is never passed.

- **Docker**: Docker's default seccomp profile can block `io_uring_setup`. Either run the container with `--security-opt seccomp=bench/vs-workerd/seccomp-iouring.json` (recommended — keeps default-deny seccomp active while allowing `io_uring` + Landlock), or rebuild `eggs` with `-Dio_uring=false` to select the `libxev` epoll backend. `-Dio_uring` is an `eggs` build option, not an `ff` option. If `eggs` was built for `io_uring` and the kernel/sandbox rejects it, `Server.create` prints `eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll` and exits with an error rather than falling back.
- **macOS / Dev**: `--simple-sandbox` is omitted automatically. Fairyfly's permission flags (`--allow-read`, `--allow-write`, `--allow-net`, `--allow-env`) and resource caps (`--max-heap`, `--max-stack`, `--cpu-budget`, `--max-log-bytes`, `--max-connections`) are still passed.
- **Other limits from `eggs`**: the daemon enforces a 5-second hatch timeout (`HATCH_TIMEOUT_MS`), a 1 ms hatch readiness probe (`HATCH_PROBE_INTERVAL_MS`), a 2-second hibernation grace period (`HIBERNATE_GRACE_MS`) before sending `SIGKILL`, and a 100 ms sweep timer (`SWEEP_INTERVAL_MS`).

---

## S3 / R2 / MinIO Snapshot Sync & Leases

S3 features activate only when **both** `--s3-endpoint` and `--s3-bucket` are set. The endpoint must start with `http://` or `https://`; only `host[:port]` is parsed (any URL path after the host is ignored). Requests use path-style URLs and are sent with `Host`, `x-amz-date`, and `x-amz-content-sha256` headers. AWS SigV4 signing is added only when **both** `--s3-access-key` and `--s3-secret-key` are set. For `https://` endpoints, CA certificates are loaded unless `--s3-insecure-tls` is passed, which disables certificate verification.

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --s3-endpoint https://your-account.r2.cloudflarestorage.com \
  --s3-bucket eggs-state \
  --s3-region auto \
  --s3-access-key "$R2_ACCESS_KEY" \
  --s3-secret-key "$R2_SECRET_KEY" \
  --backup-ms 5000 \
  --node-id node-1 \
  --advertise-addr 10.0.0.11:8787
```

### Remote Object Key Layout

Keys always include the app name, including `default`:

| Object | Key |
|---|---|
| Remote lease | `/<bucket>/eggs/<app>/<id>/lease.json` |
| SQLite snapshot | `/<bucket>/eggs/<app>/<id>/egg.db` |

### Hatch Flow (Pre-Spawn)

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
4. **Spawn `ff`** with the bootstrapper and permission/cap flags (see [Writing Eggs](writing-eggs.md)).
5. **Write local lease** `<egg_dir>/lease.txt` with the local monotonic epoch/pid (`acquireLease`). With S3 enabled, the epoch reported in `/_eggs/list` and logs is the remote lease epoch; without S3 it is the local lease epoch.

The `addr` stored in the remote lease comes from `--advertise-addr`, or defaults to `<--host>:<--port>`. It must be reachable by peer nodes and use the `host:port` form (the peer parser splits on the last `:`).

### Cross-Node Forwarding

- If another active node owns the remote lease, the receiving daemon connects to the owner's advertised address and forwards the **original** request target unchanged, adding `X-Eggs-Forwarded: 1`.
- The same HTTP streaming, WebSocket tunnel, and response-forwarding connection pipeline is used, including request body streaming.
- If a request already carries `X-Eggs-Forwarded: 1` and the node again finds itself owned by a peer, it returns `508 {"error":"cross-node forwarding loop"}`.
- `peer_forwards_total` increments once the peer address resolves and a socket is created (before the connect completes), and a `peer_forward` JSONL event is logged. Resolve/socket-init failures return `502`.

### Hibernation & Post-Exit Push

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

### Periodic Checkpoint Backup (`--backup-ms`)

Periodic backups run only when S3 is enabled and `--backup-ms > 0`. For each `warm` Egg whose `now - last_backup_ms >= backup_interval_ms` (and which is not being hibernated that sweep):

1. The daemon updates `last_backup_ms` and sends `POST /__eggs/checkpoint` (fire-and-forget).
2. The bootstrapper runs `PRAGMA wal_checkpoint(PASSIVE)` and responds.
3. The daemon immediately uploads `egg.db` with `PUT`.
4. If `pushSnapshot` returns without error (including a silent no-op if `egg.db` does not exist locally), `s3_backups_total` increments and `s3_backup` is logged. On error, `s3_backup_error` is logged.

Because the upload is of `egg.db` only and `PASSIVE` does not guarantee the WAL is fully merged/truncated, this is a best-effort periodic snapshot rather than a full WAL archive.

---

## Rolling Deploy

```sh
./zig-out/bin/eggs deploy \
  --target http://127.0.0.1:8787 \
  --app default \
  --entry ./v2.js \
  --token my-secret
```

- `eggs deploy` sends `POST /_eggs/deploy?app=<app>&entry=<entry>` without URL-encoding. The daemon validates `entry` against its **own** current working directory.
- Only `http://` targets are accepted by the CLI.
- `app` defaults to `default`; unknown valid app names are registered until `MAX_APPS` (16 total including default) is reached.
- Reload behavior for the target app's non-free slots:
  - **Warm + `in_flight == 0`**: immediately transitioned to `hibernating` and sent `/__eggs/hibernate`.
  - **Warm + `in_flight > 0`**: marked `reload_pending`; it hibernates when in-flight requests (including open WebSockets) drain to `0`, and the next request re-hatches with the new entry path.
  - **Hatching**: marked `reload_pending`, counted as reloading, and hibernated once warm and idle/drained.
- The response includes the `reloading` count of warm/hatching slots touched. A `deploys_total` counter and `app_deploy` JSONL event are emitted.

See [Observability](observability.md) for log events, metrics, and counter semantics. See [Troubleshooting](troubleshooting.md) for common failure modes.

---

## Compile-Time Tuning (`src/core/config.zig`)

`eggs` uses static preallocated pools and fixed-size buffers. To change these defaults, edit `src/core/config.zig` and rebuild. Compile-time assertions require `MAX_EGGS`, `MAX_CONNS`, and `MAX_ALARMS` to be positive multiples of 64, and `MAX_APPS <= 64`.

| Constant | Default | Effect |
|---|---|---|
| `MAX_EGGS` | `128` | Maximum non-free Egg slots (`hatching`/`warm`/`hibernating`) and `ff` processes tracked per node |
| `MAX_CONNS` | `128` | Maximum concurrent client connections in the slot pool |
| `MAX_APPS` | `16` | Maximum total apps including `default` (so at most 15 extra `--app` registrations) |
| `MAX_ALARMS` | `256` | Maximum active entries in the in-memory alarm table |
| `MAX_EGG_ID_LEN` | `64` | Maximum Egg ID length |
| `MAX_APP_NAME_LEN` | `32` | Maximum app name length |
| `READ_BUF_SIZE` | `32768` (32 KB) | Client read buffer / request streaming chunk / header limit buffer |
| `WRITE_BUF_SIZE` | `65536` (64 KB) | Response streaming buffer and rewritten forward-request buffer |
| `MAX_REQ_BODY_BYTES` | `4 * 1024 * 1024` (4 MB) | Maximum request `Content-Length` |
| `MAX_SNAPSHOT_BYTES` | `32 * 1024 * 1024` (32 MB) | Maximum S3 snapshot upload size (download response cap is this plus 8 KB) |
| `MAX_ADMIN_TOKEN_LEN` | `256` | Maximum `--admin-token` / deploy `--token` length |
| `MAX_KEEP_ALIVE_REQS` | `128` | Maximum reuse count for HTTP keep-alive on direct control/error responses |
| `HATCH_TIMEOUT_MS` | `5000` | Time to wait for an Egg's loopback port before `SIGKILL` + `504` |
| `HIBERNATE_GRACE_MS` | `2000` | Grace period after hibernate request before `SIGKILL` |
| `SWEEP_INTERVAL_MS` | `100` | Lifecycle/reap/alarm/backup sweep timer interval |
| `MAX_PATH_BYTES` | `1024` | Fixed buffer size for Egg directory, DB, boot/entry paths, and deploy entry length limit |
| `MAX_ENV_VAL_BYTES` | `1024` | Reserved constant in `config.zig` (currently not referenced elsewhere) |

Each preallocated `Conn` contains a 32 KB read buffer and 64 KB write buffer (96 KB of I/O buffers plus struct/completions), so a full pool of 128 connections preallocates roughly 12 MB of buffers.
