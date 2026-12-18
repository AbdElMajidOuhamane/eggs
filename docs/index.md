<p align="center">
  <img src="../assets/eggs-mascot.png" alt="Eggs mascot" width="120" />
</p>

# `eggs` Documentation

`eggs` is a single-binary Zig + `libxev` stateful actor daemon built specifically for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## What `eggs` Does

In a traditional stateless backend, every request hits a shared server and queries a shared database. `eggs` takes a different approach: you write a single Fairyfly module (`export default { fetch(req, ctx) }`), and `eggs` turns every entity ID into its own **isolated, persistent, scale-to-zero micro-server**:

```text
Client (HTTP / WebSocket)
   │
   ▼
eggs daemon (Zig + libxev)
   ├── /eggs/<id>/... or /apps/<app>/eggs/<id>/...
   ├── Checks local EggTable & optional S3/R2 lease
   │     ├── Owned by peer node? ──▶ Transparently forwards to peer
   │     ├── Cold? ──────────────────▶ Pulls snapshot, spawns isolated `ff` process
   │     └── Warm? ──────────────────▶ Proxies HTTP / streams / WebSockets
   │
   ▼
Isolated `ff` process (127.0.0.1:<port>)
   ├── Reads/writes ONLY <data_dir>/.../eggs/<id>/egg.db (SQLite WAL)
   ├── Enforces --max-heap, --cpu-budget, --allow-*, --simple-sandbox
   └── On idle or hibernate: checkpoints WAL, pushes S3 snapshot, exits 0 (0 MB RAM)
```

Specifically, `eggs` handles:

- **Process-level isolation**: Each Egg runs in its own `ff` OS process with Fairyfly's deny-by-default permissions, memory/CPU/log caps, `FF_WATCH_PARENT` orphan cleanup, and Linux Landlock/seccomp (`--simple-sandbox`).
- **Private SQLite persistence**: Every Egg gets its own `egg.db` (WAL mode) that survives restarts and hibernation.
- **HTTP, streaming & WebSockets**: Proxies HTTP/1.1, streams large request/response bodies with fixed buffers, and tunnels WebSockets bidirectionally.
- **Automatic hibernation & wake-up**: Sleeps idle Eggs down to 0 MB RAM and wakes them on the next request or scheduled `ctx.setAlarm(delayMs)`.
- **Multi-app & multi-node operations**: Hosts up to 16 apps (`--app`), syncs snapshots & conditional leases to HTTP/HTTPS S3/R2, runs periodic WAL backups (`--backup-ms`), forwards requests to peer owners, supports rolling reloads (`eggs deploy`), and exports Prometheus metrics (`/_eggs/metrics`) + JSONL logs.

## How to Use

### 1. Build `eggs`

```sh
zig build -Doptimize=ReleaseFast
```

### 2. Write an Egg (`app.js`)

```js
export default {
  async fetch(req, ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS hits (n INTEGER)");
    ctx.db.execNoArgs("INSERT INTO hits (n) VALUES (1)");
    const row = ctx.db.row("SELECT COUNT(*) AS total FROM hits");
    return Response.json({ id: ctx.id, hits: row.total });
  },
};
```

### 3. Start the Daemon

```sh
./zig-out/bin/eggs --entry app.js --port 8787 --idle-ms 5000 --admin-token my-secret
```

### 4. Send Requests by Egg ID

```sh
# Each ID gets its own isolated process and SQLite database
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":1}
curl -s http://127.0.0.1:8787/eggs/user-1/   # {"id":"user-1","hits":2}
curl -s http://127.0.0.1:8787/eggs/user-2/   # {"id":"user-2","hits":1}

# Check resident Eggs, metrics, or manually hibernate (pass Bearer token when --admin-token is set)
curl -s -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/list
curl -s -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/metrics
curl -s -X POST -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/hibernate/user-1
```

### 5. Deploy Updates Without Downtime

```sh
./zig-out/bin/eggs deploy --target http://127.0.0.1:8787 --app default --entry ./app_v2.js --token my-secret
```

## Guides

| Document | What you'll learn |
|---|---|
| [Getting Started](getting-started.md) | Build `eggs`, run single/multi-app examples, test HTTP, WebSockets, and hibernation |
| [Writing Eggs](writing-eggs.md) | `fetch`, `websocket`, `onAlarm`, `onHibernate`, `ctx.db` SQLite patterns, and alarms |
| [API & CLI Reference](api-reference.md) | Routing rules, `/_eggs/*` control endpoints, status codes, and all CLI flags |
| [Deployment & S3 Sync](deployment-and-s3.md) | Reverse proxies (Caddy/Nginx), Linux sandboxing, and S3/R2 conditional leases |
| [Architecture](../ARCHITECTURE.md) | Internal Zig + `libxev` design, SoA tables, and state machines |
