# Getting Started

## Installation

1. **Install Fairyfly (`ff` 0.5.0+)** on `PATH` (or pass `--ff-bin /path/to/ff`):
   ```sh
   curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/ff/main/install.sh | sh
   ```
2. **Download the `eggs` release archive** for your platform (`linux-x86_64`, `linux-aarch64`, or `macos-aarch64`) and extract `eggs` + `runtime/egg_boot.js` (plus `seccomp-iouring.json` for Linux Docker). Put `eggs` on your `PATH`.

The default `--boot-js` (`runtime/egg_boot.js`) path is relative to the daemon's current working directory, so run from the extracted release directory or pass `--boot-js /path/to/egg_boot.js`.

On Linux, `eggs` uses `io_uring` by default. If `io_uring` is unavailable on your host kernel or container, `eggs` prints `eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll` and exits — use the Linux `epoll` release binary instead, or on Docker pass `--security-opt seccomp=seccomp-iouring.json` so `io_uring` and `--simple-sandbox` both work.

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

Requests that arrive while an Egg is briefly in state `hibernating` receive `503 {"error":"egg is hibernating, retry shortly"}`. Once the process exits and the next 100 ms sweep clears the slot, the next request hatches a fresh process.

To protect control routes, add `--admin-token <secret>` and send `Authorization: Bearer <secret>` on `/_eggs/*` routes other than health. Egg routes themselves are not protected by `--admin-token`.

## 2. Inspect Local State on Disk

Default app Eggs live under `<data_dir>/eggs/<id>/`; named app Eggs live under `<data_dir>/apps/<app>/eggs/<id>/`. With the default `--data-dir .eggs-data`:

```text
.eggs-data/
├── eggs/
│   ├── alpha/
│   │   ├── egg.db        # alpha's private SQLite database
│   │   ├── lease.txt     # local monotonic epoch lease
│   │   └── alarm.txt     # only if an alarm is pending
│   └── beta/
│       ├── egg.db
│       └── lease.txt
└── apps/
    └── chat/
        └── eggs/
            └── room-1/
                ├── egg.db
                ├── lease.txt
                └── alarm.txt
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

With S3 sync enabled, an active `lease.json` and `egg.db` snapshot also exist remotely under `/<bucket>/eggs/<app>/<id>/` (the app segment is literally `default` for the default app). See [Deployment & S3 Sync](deployment-and-s3.md).

## 3. Run Multi-App Mode (HTTP + WebSockets + Alarms)

`eggs` supports up to `MAX_APPS = 16` total apps including the default app, so you can pass at most 15 additional `--app <name>=<path>` flags. The name `default` is already taken and cannot be registered again.

```sh
eggs \
  --entry counter.js \
  --app chat=chat.js \
  --port 8787 \
  --idle-ms 5000
```

Test the `chat` app:

```sh
# Schedule an alarm on room-1 (fires in 500ms; daemon checks every 100ms)
curl -s -X POST -H "Content-Type: application/json" -d '{"in_ms":500}' \
  http://127.0.0.1:8787/apps/chat/eggs/room-1/schedule

# Wait past in_ms plus sweep timing, then read history (alarms_run will be 1)
sleep 1
curl -s http://127.0.0.1:8787/apps/chat/eggs/room-1/history
```

You can also schedule/cancel alarms through the control API (protected when `--admin-token` is set):

```sh
curl -s -X POST "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1?in_ms=500"
curl -s -X DELETE "http://127.0.0.1:8787/_eggs/apps/chat/alarm/room-1"
```

Connect to the WebSocket room using Fairyfly:

```sh
ff -e '
const ws = new WebSocket("ws://127.0.0.1:8787/apps/chat/eggs/room-1/ws");
ws.onopen = () => ws.send("hello from ff");
ws.onmessage = (e) => { console.log(e.data); ws.close(); };
' --allow-net=127.0.0.1:8787
```

Next: [Writing Eggs](writing-eggs.md), [AI Agents Guide](ai-agents.md), or the full [API & CLI Reference](api-reference.md).
