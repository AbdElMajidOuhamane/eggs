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

## S3 / R2 / MinIO Snapshot Sync & Conditional Leases

When `--s3-endpoint` and `--s3-bucket` are provided, `eggs` coordinates Egg ownership and durable SQLite snapshots across nodes using HTTP/1.1 + AWS SigV4:

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --s3-endpoint http://127.0.0.1:9000 \
  --s3-bucket eggs-state \
  --s3-region us-east-1 \
  --s3-access-key minioadmin \
  --s3-secret-key minioadmin \
  --node-id node-1
```

### How It Works

1. **Pre-Hatch Lease (CAS)**:
   - `GET /<bucket>/eggs/<app>/<id>/lease.json` reads the current `epoch` and `ETag`.
   - `PUT` writes `epoch + 1` with `If-None-Match: *` (first boot) or `If-Match: <etag>` (existing).
   - If another node acquired the lease concurrently, S3 returns `412 Precondition Failed` and `eggs` aborts hatch with `409 Conflict` to prevent split-brain.
2. **Pre-Hatch Snapshot Pull**:
   - `GET /<bucket>/eggs/<app>/<id>/egg.db` downloads the latest SQLite database and atomically renames it into `<egg_dir>/egg.db` before spawning `ff`.
3. **Post-Hibernate Snapshot Push**:
   - After `ff` runs `PRAGMA wal_checkpoint(TRUNCATE)` and exits `0`, `eggs` uploads `egg.db` via `PUT` and updates `lease.json` to `state: "hibernated"`.

> **Note**: `src/storage/s3.zig` speaks plain `http://` (ideal for VPC-local MinIO/R2 gateways or a local TLS sidecar like `stunnel`/Caddy). Snapshot size is capped at `MAX_SNAPSHOT_BYTES` (`32 MB` in `src/core/config.zig`).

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
