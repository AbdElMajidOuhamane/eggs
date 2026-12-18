# Deployment & S3 Sync

## Reverse Proxy (TLS & WebSockets)

`eggs` binds to `127.0.0.1:8787` by default and speaks plain HTTP/1.1 + WebSocket upgrades. In production, place **Caddy** or **Nginx** in front for TLS termination.

### Caddy

```caddyfile
eggs.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

Caddy automatically forwards `Upgrade: websocket` and `Connection: Upgrade` headers.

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

---

## Linux Security & Sandboxing

On Linux, `eggs` enables Fairyfly's `--simple-sandbox` by default (Landlock LSM + seccomp-bpf keeping `io_uring_enter` fast while blocking `execve`, `ptrace`, `mount`, `bpf`, and kernel module syscalls).

- **Docker**: Docker's default seccomp profile blocks `io_uring_setup`. Either run with `--security-opt seccomp=unconfined` or build `eggs` and `ff` with `-Dio_uring=false` (epoll).
- **macOS / Dev**: `--simple-sandbox` is automatically omitted on non-Linux hosts; Fairyfly's `--allow-*` permission gates and resource caps (`--max-heap`, `--max-stack`, `--cpu-budget`, `--max-log-bytes`, `--max-connections`) still apply.
- **Disabling Linux sandbox**: Pass `--no-sandbox` if running inside an unprivileged container that blocks Landlock/seccomp.

---

## S3 / R2 / MinIO Snapshot Sync, Periodic WAL Backup & Cross-Node Forwarding

`eggs` supports direct **HTTP and HTTPS (TLS 1.2/1.3)** S3/R2 endpoints with AWS SigV4 signing, periodic WAL backups (`--backup-ms`), and transparent cross-node forwarding (`--advertise-addr`):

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

### How It Works

1. **Pre-Hatch Lease (CAS) & Cross-Node Forwarding**:
   - `GET /<bucket>/eggs/<app>/<id>/lease.json` checks if an active peer already owns the Egg. If another node owns it (`"state":"active"` and `"node" != node_id`), the receiving node transparently proxies the HTTP/WebSocket request to the owner's `addr` (with an `X-Eggs-Forwarded: 1` loop guard).
   - Otherwise `PUT` writes `epoch + 1` with `If-None-Match: *` (first boot) or `If-Match: <etag>` (existing).
2. **Pre-Hatch Snapshot Pull**:
   - `GET /<bucket>/eggs/<app>/<id>/egg.db` downloads the latest SQLite database and atomically renames it into `<egg_dir>/egg.db` before spawning `ff`.
3. **Periodic WAL Backup (`--backup-ms`)**:
   - While an Egg is warm, `eggs` periodically triggers `PRAGMA wal_checkpoint(PASSIVE)` and uploads `egg.db` to S3/R2 so committed writes survive sudden node failure.
4. **Post-Hibernate Snapshot Push**:
   - After `ff` runs `PRAGMA wal_checkpoint(TRUNCATE)` and exits `0`, `eggs` uploads `egg.db` via `PUT` and updates `lease.json` to `state: "hibernated"`.

## Observability & One-Command Deploy

- **Structured JSONL Logs**: Daemon and Egg lifecycle events (`daemon_start`, `egg_hatch`, `egg_hibernate`, `egg_crash`, `s3_backup`, `peer_forward`, `app_deploy`) are emitted as JSON lines to `stderr`.
- **Admin Auth (`--admin-token`)**: Protect `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, `/_eggs/hibernate`, and `/_eggs/alarm` with a Bearer token (`/_eggs/health` stays public). Required when linking a VPS to a remote control plane.
- **Prometheus Metrics**: Scrape `GET /_eggs/metrics` for `eggs_active_eggs`, `eggs_requests_total`, `eggs_spawns_total`, `eggs_s3_backups_total`, `eggs_peer_forwards_total`, and `eggs_deploys_total`.
- **Zero-Downtime Rolling Deploy**:
  ```sh
  ./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./v2.js --token my-secret
  ```
  Idle Eggs hibernate immediately; busy Eggs drain in-flight requests and reload on the next request.

---

## Compile-Time Tuning (`src/core/config.zig`)

`eggs` uses static preallocated pools with zero hot-path allocations. To scale beyond the defaults, adjust the constants in [src/core/config.zig](../src/core/config.zig) and rebuild:

| Constant | Default | Effect |
|---|---|---|
| `MAX_EGGS` | `128` | Maximum concurrent warm/hatching `ff` processes per node |
| `MAX_CONNS` | `128` | Maximum concurrent client connections (`128 * 96 KB` preallocated) |
| `MAX_APPS` | `16` | Maximum `--app` bundles |
| `MAX_ALARMS` | `256` | Maximum pending durable alarms |
| `MAX_REQ_BODY_BYTES` | `4 MB` | Maximum streamed request body size |
| `MAX_SNAPSHOT_BYTES` | `32 MB` | Maximum S3 snapshot upload/download size |
| `MAX_ADMIN_TOKEN_LEN` | `256` | Maximum `--admin-token` / `--token` byte length |
| `MAX_KEEP_ALIVE_REQS` | `128` | Maximum HTTP/1.1 keep-alive requests per client socket |
