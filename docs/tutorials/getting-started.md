---
title: Getting Started
description: Build eggs, run your first stateful Egg, and observe hatching, isolation, and hibernation.
type: tutorial
audience: beginners
---

# Getting Started

In this tutorial you will install `eggs`, run a SQLite-backed counter Egg, hatch and hibernate it, inspect its state on disk, and run a multi-app setup with WebSockets and alarms.

## Installation

### Prebuilt standalone binary (recommended)

```sh
curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/eggs/main/install.sh | sh
```

This verifies the SHA-256 checksum and installs the standalone `eggs` binary (with Fairyfly `ff` embedded) to `~/.local/bin/eggs`. On Linux you can choose the `epoll` fallback with `EGGS_BACKEND=epoll`. Update anytime with `eggs upgrade` (or check without installing via `eggs upgrade --check`).

If you already have Fairyfly (`ff` 0.6.0+) installed, `eggs` uses it automatically (checking `PATH`, then next to the `eggs` binary, then `~/.local/bin/ff`, verifying `ff --version >= 0.6.0`). Otherwise it extracts the embedded `ff` into `~/.cache/eggs/` (falling back to `<data_dir>/.runtime/`). Pass `--ff-bin /path/to/ff` to override.

### Manual archive or source build

Download the release archive for your platform (`eggs-linux-x86_64.tar.gz`, `eggs-linux-aarch64.tar.gz`, `eggs-macos-aarch64.tar.gz`, or `eggs-macos-x86_64.tar.gz`; Linux `eggs-<arch>-epoll.tar.gz` archives are also published) and extract `eggs` (plus `seccomp-iouring.json` from Linux `io_uring` archives for Docker), or build from source with `zig build -Doptimize=ReleaseFast` (slim `< 1 MB`, requires external `ff` 0.6.0+) or `make build-standalone-local`.

The Fairyfly bootstrappers (`runtime/egg_boot.js` and `runtime/egg_pool_worker.js`) are embedded in the `eggs` binary and materialized into `<data_dir>/.runtime/` on startup, so no separate runtime files are required. Use `--boot-js <path>` or `--pool-boot-js <path>` only to override the embedded scripts with custom ones. Run `eggs --version` (or `eggs version`) to check the installed build.

On Linux, `eggs` uses `io_uring` by default. If `io_uring` is unavailable on your host kernel or container, `eggs` prints `eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll` and exits — use the Linux `epoll` release binary instead, or on Docker pass `--security-opt seccomp=seccomp-iouring.json` so `io_uring` and `--simple-sandbox` both work.

### Docker (Linux `io_uring`)

Build from the included multi-stage `Dockerfile` (`debian:bookworm` → `alpine:3.24`, static musl standalone binary with embedded `ff` running as non-root `app`):

```sh
docker build -t eggs .
# Optional epoll fallback: docker build --build-arg IO_URING=false -t eggs:epoll .

docker run --rm \
  --security-opt seccomp=seccomp-iouring.json \
  -p 127.0.0.1:8787:8787 \
  eggs --host 0.0.0.0 --port 8787 --data-dir /data --entry /app/counter.js
```

## 1. Run Your First Egg (`counter.js`)

Create a minimal SQLite-backed counter `counter.js`:

```js
export default {
  async fetch(req, ctx) {
    ctx.db.execNoArgs(`
      BEGIN;
      CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, val INTEGER NOT NULL);
      INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0);
      COMMIT;
    `);
    const path = req.url.split("?")[0];
    if (req.method === "POST" && path === "/inc") {
      ctx.db.execNoArgs("UPDATE kv SET val = val + 1 WHERE key = 'count'");
    }
    const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
    return Response.json({ id: ctx.id, count: row.val });
  },
};
```

Start `eggs` with a 5-second idle hibernation timeout:

```sh
eggs --entry counter.js --port 8787 --idle-ms 5000
```

You should see the startup card with `listen http://127.0.0.1:8787` and the `default` app pointing at `counter.js`.

In another terminal, test hatching, isolation, and hibernation:

```sh
# 1. Check daemon health (public even with --admin-token)
curl -s http://127.0.0.1:8787/_eggs/health
# {"ok":true}

# 2. Hatch and increment Egg "alpha"
curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc
# {"id":"alpha","count":1}

curl -s -X POST http://127.0.0.1:8787/eggs/alpha/inc
# {"id":"alpha","count":2}

# 3. Hatch a separate isolated Egg "beta"
curl -s -X POST http://127.0.0.1:8787/eggs/beta/inc
# {"id":"beta","count":1}

# 4. Inspect active Eggs and daemon stats / metrics
curl -s http://127.0.0.1:8787/_eggs/list
curl -s http://127.0.0.1:8787/_eggs/stats
curl -s http://127.0.0.1:8787/_eggs/metrics

# 5. Manually hibernate "alpha" (or wait 5s for automatic idle hibernation)
curl -s -X POST http://127.0.0.1:8787/_eggs/hibernate/alpha
# {"ok":true,"app":"default","id":"alpha","state":"hibernating"}

# 6. Wait for the old process to exit and the 100ms sweep to reap its slot,
#    then re-hatch "alpha" — SQLite state survived hibernation.
sleep 0.2
curl -s http://127.0.0.1:8787/eggs/alpha/count
# {"id":"alpha","count":2}
```

**Success check:** `alpha` and `beta` report independent counts, and `alpha` still returns `2` after hibernating and re-hatching.

Requests that arrive while an Egg is briefly in state `hibernating` receive `503 {"error":"egg is hibernating, retry shortly"}`. Once the process exits and the next 100 ms sweep clears the slot, the next request hatches a fresh process.

To protect control routes, add `--admin-token <secret>` and send `Authorization: Bearer <secret>` on `/_eggs/*` routes other than health. Without `--admin-token`, all protected control routes (including read-only stats, metrics, and list, plus deploy, hibernate, alarm, and migrate) are only allowed on a loopback bind host and reject requests with any non-empty `Origin` header or `Sec-Fetch-Site: cross-site`. Egg routes themselves are not protected by `--admin-token`.

## 2. Inspect Local State on Disk

Default app Eggs live under `<data_dir>/eggs/<id>/`; named app Eggs live under `<data_dir>/apps/<app>/eggs/<id>/`. With the default `--data-dir .eggs-data`:

```text
.eggs-data/
├── .runtime/
│   ├── egg_boot.js        # embedded process/zygote bootstrapper (written at startup)
│   └── egg_pool_worker.js # embedded pool worker (written at startup)
├── eggs/
│   ├── alpha/
│   │   ├── egg.db        # alpha's private SQLite database
│   │   ├── lease.txt     # local monotonic epoch lease
│   │   └── alarm.txt     # only if an alarm is pending
│   └── beta/
│       ├── egg.db
│       └── lease.txt
└── apps/
    └── wsecho/
        └── eggs/
            └── room-1/
                ├── egg.db
                └── lease.txt
```

`lease.txt` is written atomically via temp file + rename:

```text
epoch=1
pid=12345
acquired_ms=123456789
state=active
```

After the process exits and is reaped, the local lease is marked released:

```text
epoch=1
pid=0
released_ms=123456999
state=hibernated
```

With S3 sync enabled, remote objects also exist under `/<bucket>/eggs/<app>/<id>/`: an active `lease.json` (with `region` and `expires_ms` TTL), `egg.db` snapshot, `snapshot.json` snapshot-epoch marker, `manifest.json`, optional WAL segments under `wal/<base_epoch>/<seq>.wal`, and optional `alarm.json` (the app segment is literally `default` for the default app). See [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md) and the [limits reference](../reference/limits-and-defaults.md#remote-object-keys).

## 3. Run Multi-App Mode (HTTP + WebSockets + Alarms)

`eggs` supports up to `MAX_APPS = 16` total apps including the default app, so you can pass at most 15 additional `--app <name>=<path>` flags. The name `default` is already taken and cannot be registered again.

```sh
eggs \
  --entry counter.js \
  --app alarm=examples/alarm/index.js \
  --app wsecho=examples/wsecho/index.js \
  --port 8787 \
  --idle-ms 5000
```

Test the `alarm` app:

```sh
# Schedule an alarm on room-1 (fires in 500ms; daemon checks every 100ms)
curl -s -X POST -H "Content-Type: application/json" \
  -d '{"delayMs":500,"note":"wake-up"}' \
  http://127.0.0.1:8787/apps/alarm/eggs/room-1/schedule

# Wait past delayMs plus sweep timing, then read status (firedCount will be 1)
sleep 1
curl -s http://127.0.0.1:8787/apps/alarm/eggs/room-1/status
```

You can also schedule/cancel alarms through the control API (protected when `--admin-token` is set):

```sh
curl -s -X POST "http://127.0.0.1:8787/_eggs/apps/wsecho/alarm/room-1?in_ms=500"
curl -s -X DELETE "http://127.0.0.1:8787/_eggs/apps/wsecho/alarm/room-1"
```

Connect to the `wsecho` WebSocket room using Fairyfly:

```sh
ff -e '
const ws = new WebSocket("ws://127.0.0.1:8787/apps/wsecho/eggs/room-1/ws");
ws.onopen = () => ws.send("hello from ff");
ws.onmessage = (e) => { console.log(e.data); ws.close(); };
' --allow-net=127.0.0.1:8787
```

**Success check:** the alarm fires (`firedCount: 1`) with the `wake-up` entry in its history, and the WebSocket client receives `[room-1] hello from ff`.

## Optional Next Experiments

Try the newer scaling and connection features:

- **Pre-warmed zygotes and LRU eviction:** add `--zygote-pool 2 --max-active-eggs 2`; watch `eggs_zygote_claims_total` and `eggs_evictions_total` in `/_eggs/metrics`.
- **WS/SSE hibernation:** add `--ws-hibernate-ms 400 --idle-ms 400`; keep a WebSocket open idle and watch the Egg hibernate while pings still get pongs locally and the next message wakes it.
- **Pool isolation:** run with `--isolation=pool --pool-workers 2`; multiple Eggs share worker processes with per-Egg SQLite/ctx isolation.
- **Storage quota:** add `--max-stored-eggs 2`; after two Egg directories exist in the app, a new Egg ID returns `507 {"error":"max stored eggs quota exceeded"}` while existing IDs keep working.
- **Multi-node region routing and migration:** see [Sync State with S3](../how-to/sync-state-with-s3.md) and [Configure Permissions and Sandboxing](../how-to/configure-permissions.md) for `--allow-peer` peer allowlisting.
- **Build, test, fuzz, and benchmark:** see [Build, Test, and Benchmark](../how-to/build-test-and-benchmark.md).

## Next steps

- [Write an Egg](../how-to/write-an-egg.md) — build your own HTTP + SQLite + WebSocket module.
- [Build Your First AI Agent](build-your-first-ai-agent.md) — apply the same ideas to a stateful agent.
- [Examples](../../examples/README.md) — browse all 25 runnable examples.
- [How `eggs` Works](../explanation/how-eggs-works.md) — understand the actor and lifecycle model.
- [API & CLI Reference](../reference/api-and-cli.md) — every route, status code, and flag.
