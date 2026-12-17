# `eggs` Documentation

`eggs` is a single-binary, TigerStyle Zig + `libxev` stateful-cell daemon (`celld` architecture) built specifically for the **Fairyfly (`ff`)** JavaScript/TypeScript runtime.

## What `eggs` Does

In a traditional stateless backend, every request hits a shared server and queries a shared database. With `eggs`, each logical entity (a user, tenant, chat room, workflow, or game session) is an **Egg**:

1. **Hatches on demand**: On the first request to `/eggs/<id>/...`, `eggs` spawns an isolated `ff` OS process (~5 MB RSS, ~10 ms cold start) locked down with Fairyfly's deny-by-default permissions (`--allow-read`, `--allow-write`, `--allow-net`, `--max-heap`, `--cpu-budget`, and `--simple-sandbox` on Linux).
2. **Owns private SQLite state**: Every Egg gets its own `egg.db` (WAL mode) inside `<data_dir>/eggs/<id>/`. No Egg can read or write another Egg's database.
3. **Proxies HTTP, streaming, and WebSockets**: `eggs` forwards HTTP/1.1 requests, streams large bodies (`<= 4 MB` requests, unbounded responses) with zero heap allocations, and tunnels WebSockets bidirectionally.
4. **Hibernates when idle**: After `--idle-ms` of inactivity (or `POST /_eggs/hibernate/<id>`), `ff` checkpoints the SQLite WAL, closes the database, and exits `0` — dropping memory usage to **0 MB** while preserving state.
5. **Wakes up on requests or alarms**: The next request — or a scheduled `ctx.setAlarm(delayMs)` — re-hatches the Egg with its SQLite state intact (and optionally pulls/pushes snapshots to S3/R2).

## Guides

| Document | What you'll learn |
|---|---|
| [Getting Started](getting-started.md) | Build `eggs`, run single/multi-app examples, test HTTP, WebSockets, and hibernation |
| [Writing Eggs](writing-eggs.md) | `fetch`, `websocket`, `onAlarm`, `onHibernate`, `ctx.db` SQLite patterns, and alarms |
| [API & CLI Reference](api-reference.md) | Routing rules, `/_eggs/*` control endpoints, status codes, and all CLI flags |
| [Deployment & S3 Sync](deployment-and-s3.md) | Reverse proxies (Caddy/Nginx), Linux sandboxing, and S3/R2 conditional leases |
| [Architecture](../ARCHITECTURE.md) | Internal Zig + `libxev` + TigerStyle design, SoA tables, and state machines |
