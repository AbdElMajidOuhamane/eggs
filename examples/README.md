# Eggs Examples

A suite of 25 runnable examples built on **Eggs** and **Fairyfly (`ff` 0.6.0)**, covering stateful actors, durable storage, realtime messaging, scheduling, workflows, RPC, agents, and built-in Fairyfly backend primitives.

Examples are designed for both `--isolation=process` (default) and `--isolation=pool` modes. One caveat: inbound WebSocket examples (`wsecho` and `collab-doc`) require process isolation because the pool worker does not wire `mod.websocket`; outbound WebSocket usage (`wsclient`) works in both modes.

## Examples

| Example | Entry | What it demonstrates |
|---|---|---|
| `hello/` | `examples/hello/index.js` | Stateless `fetch` handler (`/`, `/hello?name=...`, `/health`) |
| `webapi/` | `examples/webapi/index.js` | `URL`, `URLSearchParams`, `Headers`, `TextEncoder`/`TextDecoder`, `btoa`/`atob`, `crypto.subtle` (SHA-256 & HMAC), `Blob`, `EventTarget` |
| `static-assets/` | `examples/static-assets/index.js` | Static file server (`Response.file()`) with `_headers` and `_redirects` rules |
| `counter/` | `examples/counter/index.js` | SQLite-backed Durable Egg counter (`inc`, `dec`, `reset`, `count`); re-exported by `examples/counter.js` |
| `vectordb/` | `examples/vectordb/index.js` | Per-Egg nearest-color & vector similarity search (Euclidean / cosine) in SQLite |
| `d1/` | `examples/d1/index.js` | Relational SQLite guestbook CRUD on `ctx.db` |
| `r2/` | `examples/r2/index.js` | Object storage client using built-in SigV4 `S3Client` (presign, put, get, head, list, delete) |
| `kv/` | `examples/kv/index.js` | Persistent CRC-framed `KV.open()` store inside `ctx.dir` with TTL, `incr`, `list`, and `onHibernate` cleanup |
| `queues/` | `examples/queues/index.js` | Durable SQLite-backed `Queue.open()` with retries, backoff, dead-letter queue, and `onHibernate` cleanup |
| `async/` | `examples/async/index.js` | Async timers (`setTimeout`) paired with durable SQLite storage |
| `body/` | `examples/body/index.js` | Text, JSON, SHA-256 digest, `ReadableStream` streaming, and `Blob.slice()` |
| `router/` | `examples/router/index.js` | Gateway Egg forwarding requests and fanning out parallel `fetch` calls to other Eggs |
| `wsecho/` | `examples/wsecho/index.js` | WebSocket echo/broadcast room with SQLite message history and hibernation support |
| `wsclient/` | `examples/wsclient/index.js` | Outbound `WebSocket` client inside an Egg with transcript logging |
| `alarm/` | `examples/alarm/index.js` | Durable alarm scheduling and cancellation (`ctx.setAlarm` / `ctx.cancelAlarm` / `onAlarm`) |
| `cron/` | `examples/cron/index.js` | In-process `ff.cron` (`@every ...`) and durable alarm-driven repeating ticks |
| `workflow/` | `examples/workflow/index.js` | Multi-step durable workflow (`collect` -> `compute` -> `report`) with optional alarm resumption |
| `rpc/` | `examples/rpc/index.js` | Egg-to-Egg JS RPC using a `Proxy` stub over `POST /__rpc` |
| `pi/` | `examples/pi/index.js` | Stateful AI agent loop with SQLite memory, safe tools (`calc`, `save_note`, `list_notes`, `schedule_followup`), and optional OpenAI-compatible LLM config |
| `auth-jwt/` | `examples/auth-jwt/index.js` | Auth & session Egg with `crypto.bcrypt`, HS256 `jwt`, `cookies`, and SQLite `jti` token revocation |
| `ratelimit/` | `examples/ratelimit/index.js` | Fixed-window `RateLimiter`, LRU+TTL `Cache`, and SQLite allow/block audit stats |
| `schema-api/` | `examples/schema-api/index.js` | Type-safe REST API validated with `new Schema(...)` / `safeParse` and persisted in SQLite |
| `sse/` | `examples/sse/index.js` | Server-Sent Events (`text/event-stream`) live push and `Last-Event-ID` replay from SQLite |
| `collab-doc/` | `examples/collab-doc/index.js` | Real-time collaborative document with optimistic concurrency, revision history/revert, and WebSocket sync |
| `webhooks/` | `examples/webhooks/index.js` | Reliable outbound webhook dispatcher with HMAC-SHA256 signing, `retry()`, `CircuitBreaker`, and delivery log |

## Quickstart

Run any example directly with `eggs`:

```sh
./zig-out/bin/eggs --entry examples/counter/index.js
```

```sh
curl -X POST 'http://127.0.0.1:8787/eggs/alpha/inc'
curl -X POST 'http://127.0.0.1:8787/eggs/beta/inc?by=5'
curl 'http://127.0.0.1:8787/eggs/alpha/count'
```

Examples that call outbound HTTP/WebSocket endpoints (`r2`, `router`, `rpc`, `wsclient`, or `pi` with a remote LLM) need `--allow-net`:

```sh
./zig-out/bin/eggs \
  --entry examples/router/index.js \
  --app counter=examples/counter/index.js \
  --allow-net=127.0.0.1:8787

curl 'http://127.0.0.1:8787/eggs/gw/to/counter-1/inc?app=counter' -X POST
```

## Verify All Examples

```sh
sh examples/verify.sh
```
