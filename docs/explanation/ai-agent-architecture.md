---
title: AI Agent Architecture
description: Why the eggs actor model fits stateful AI agents and how the pieces scale.
type: explanation
---

# AI Agent Architecture

`eggs` maps naturally to multi-agent AI systems: in the default process isolation mode every agent instance (or user session / task) runs as its own isolated `ff` OS process with a private SQLite database (`ctx.db`), durable wake-up alarms (`ctx.setAlarm` / `onAlarm`), and scale-to-zero hibernation. Optional `--zygote-pool` keeps pre-warmed standby processes for faster hatches, and `--isolation=pool` can multiplex Eggs into shared workers when lower memory matters more than per-agent process isolation.

For the hands-on path, see [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) and [Build Multi-Agent Apps](../how-to/build-multi-agent-apps.md).

## Why `eggs` Fits AI Agents

- **1 Agent = 1 Isolated Egg**: Conversation history, tool state, and memory live in `<egg_dir>/egg.db` — zero shared-database contention or cross-agent data leaks.
- **Scale-to-Zero Memory**: Idle agents hibernate (`onHibernate` + `wal_checkpoint(TRUNCATE)`) and drop to **0 MiB RAM**, waking in a few milliseconds on the next message. `--max-active-eggs` bounds warm agents with LRU eviction; `--max-stored-eggs` bounds persisted agent directories per app (`507` for new IDs above the cap).
- **Autonomous Wake-Ups**: `ctx.setAlarm(delayMs)` schedules retries, follow-ups, or periodic checks even after the agent has hibernated. With S3 enabled, both `ctx.setAlarm(delayMs)` (replicated on warm sweep, hibernation, or migration) and control-API alarms persist to `alarm.json` and are discovered by other nodes.
- **Kernel Guardrails**: Each agent runs under deny-by-default `--allow-read/write/net/env`, heap/CPU caps, optional `--worker-heap`/`--wall-timeout`/`--deny-net`, and Linux Landlock + seccomp-bpf (`--simple-sandbox`). Zygote/pool workers are scoped to the app eggs directory. Control routes require `--admin-token` on non-loopback hosts (or loopback + no `Origin`/cross-site when no token), and peer forwarding supports `--allow-peer` allowlisting plus forbidden-IP filtering.

## Secrets and Environment Isolation

`eggs` intentionally runs every Egg with `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN` and only passes those variables plus `FF_WATCH_PARENT` and `PATH` into the child process. Arbitrary host environment variables (like `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of agent code, route outbound LLM calls through a local proxy/gateway allowed via `--allow-net` or pass scoped per-request tokens in headers.

## Idle Hibernation vs. Slow LLM Calls

Active HTTP `fetch` requests and open WebSockets increment `in_flight`, so an Egg will **not** idle-hibernate while a request is in progress. Tune `--idle-ms` based on how long you want warm agents to stay in memory between turns — trading RAM against a few-millisecond cold hatch.

## Multi-Node Scale

Enable `--s3-endpoint`, `--s3-bucket`, `--node-id`, `--advertise-addr`, `--region`, and `--region-peer` so agent SQLite state syncs to S3/R2 (snapshots + `snapshot.json` + WAL segments/manifests), alarms replicate, and requests transparently forward to the node holding the agent's TTL-renewed lease (or the target region peer via `X-Egg-Region`/`region=`). Add `--allow-peer <host:port>` entries to allowlist peer destinations (region peers are implicitly allowed; forbidden IP ranges are always rejected). `ctx.setAlarm` state and tool context live in `<egg_dir>/egg.db`; live migration is available via `POST /_eggs/migrate/<id>?region=<name>`. The lease and snapshot model is described in [S3 Leases and Snapshots](s3-leases-and-snapshots.md); setup steps are in [Sync State with S3](../how-to/sync-state-with-s3.md) and [Configure Permissions and Sandboxing](../how-to/configure-permissions.md).

## Related

- [How `eggs` Works](how-eggs-works.md) — actor model and lifecycle.
- [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) — tutorial.
- [Build Multi-Agent Apps](../how-to/build-multi-agent-apps.md) — multi-role setup and production notes.
- [Alarm Lifecycle](alarm-lifecycle.md) — wake-up delivery guarantees.
