# Getting Started

## Prerequisites

- **Zig 0.17.1** (`zig version` -> `0.17.1`)
- **Fairyfly (`ff`)** installed on your `PATH` (or pass `--ff-bin /path/to/ff`)

## Build & Test

```sh
# Run all Zig unit tests
zig build test

# Build debug binary -> zig-out/bin/eggs
zig build

# Build optimized release binary
zig build -Doptimize=ReleaseFast

# Linux only: select epoll instead of io_uring (e.g. restricted Docker seccomp)
zig build -Doptimize=ReleaseFast -Dio_uring=false
```

## 1. Run Your First Egg (`counter.js`)

Start `eggs` with a 5-second idle hibernation timeout:

```sh
./zig-out/bin/eggs --entry examples/counter.js --port 8787 --idle-ms 5000
```

In another terminal, test hatching, isolation, and hibernation:

```sh
# 1. Check daemon health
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

# 4. Inspect active Eggs and daemon stats
curl -s http://127.0.0.1:8787/_eggs/list
curl -s http://127.0.0.1:8787/_eggs/stats

# 5. Manually hibernate "alpha" (or wait 5s for automatic idle hibernation)
curl -s -X POST http://127.0.0.1:8787/_eggs/hibernate/alpha
# {"ok":true,"app":"default","id":"alpha","state":"hibernating"}

# 6. Re-hatch "alpha" — SQLite state survived hibernation
curl -s http://127.0.0.1:8787/eggs/alpha/count
# {"id":"alpha","count":2}
```

## 2. Inspect Local State on Disk

Look inside `.eggs-data/`:

```text
.eggs-data/
└── eggs/
    ├── alpha/
    │   ├── egg.db        # alpha's private SQLite database
    │   └── lease.txt     # monotonic epoch + PID + state=active|hibernated
    └── beta/
        ├── egg.db
        └── lease.txt
```

## 3. Run Multi-App Mode (HTTP + WebSockets + Alarms)

You can mount up to 16 distinct app bundles on one `eggs` daemon using `--app <name>=<path>`:

```sh
./zig-out/bin/eggs \
  --entry examples/counter.js \
  --app chat=examples/chat.js \
  --port 8787 \
  --idle-ms 5000
```

Test the `chat` app:

```sh
# Schedule an alarm on room-1 (fires in 500ms)
curl -s -X POST -H "Content-Type: application/json" -d '{"in_ms":500}' \
  http://127.0.0.1:8787/apps/chat/eggs/room-1/schedule

# Wait 600ms and read history (alarms_run will be 1)
sleep 0.6
curl -s http://127.0.0.1:8787/apps/chat/eggs/room-1/history
```

Connect to the WebSocket room using Fairyfly:

```sh
ff -e '
const ws = new WebSocket("ws://127.0.0.1:8787/apps/chat/eggs/room-1/ws");
ws.onopen = () => ws.send("hello from ff");
ws.onmessage = (e) => { console.log(e.data); ws.close(); };
' --allow-net=127.0.0.1:8787
```

Next: [Writing Eggs](writing-eggs.md).
