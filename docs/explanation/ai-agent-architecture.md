---
title: AI Agent Architecture
description: Why the eggs actor model fits stateful AI agents and how the pieces scale.
type: explanation
---

# AI Agent Architecture

`eggs` maps naturally to multi-agent AI systems: every agent instance (or user session / task) runs as its own isolated `ff` OS process with a private SQLite database (`ctx.db`), durable wake-up alarms (`ctx.setAlarm` / `onAlarm`), and scale-to-zero hibernation.

For the hands-on path, see [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) and [Build Multi-Agent Apps](../how-to/build-multi-agent-apps.md).

## Why `eggs` Fits AI Agents

- **1 Agent = 1 Isolated Egg**: Conversation history, tool state, and memory live in `<egg_dir>/egg.db` — zero shared-database contention or cross-agent data leaks.
- **Scale-to-Zero Memory**: Idle agents hibernate (`onHibernate` + `wal_checkpoint(TRUNCATE)`) and drop to **0 MiB RAM**, waking in a few milliseconds on the next message.
- **Autonomous Wake-Ups**: `ctx.setAlarm(delayMs)` schedules retries, follow-ups, or periodic checks even after the agent has hibernated.
- **Kernel Guardrails**: Each agent runs under deny-by-default `--allow-read/write/net/env`, heap/CPU caps, and Linux Landlock + seccomp-bpf (`--simple-sandbox`).

## Secrets and Environment Isolation

`eggs` intentionally runs every Egg with `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR` and only passes those variables plus `FF_WATCH_PARENT` and `PATH` into the child process. Arbitrary host environment variables (like `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of agent code, route outbound LLM calls through a local proxy/gateway allowed via `--allow-net` or pass scoped per-request tokens in headers.

## Idle Hibernation vs. Slow LLM Calls

Active HTTP `fetch` requests and open WebSockets increment `in_flight`, so an Egg will **not** idle-hibernate while a request is in progress. Tune `--idle-ms` based on how long you want warm agents to stay in memory between turns — trading RAM against a few-millisecond cold hatch.

## Multi-Node Scale

Enable `--s3-endpoint`, `--s3-bucket`, `--node-id`, and `--advertise-addr` so agent SQLite state syncs to S3/R2 and requests transparently forward to the node holding that agent's lease. The lease and snapshot model is described in [S3 Leases and Snapshots](s3-leases-and-snapshots.md); setup steps are in [Sync State with S3](../how-to/sync-state-with-s3.md).

## Related

- [How `eggs` Works](how-eggs-works.md) — actor model and lifecycle.
- [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) — tutorial.
- [Build Multi-Agent Apps](../how-to/build-multi-agent-apps.md) — multi-role setup and production notes.
- [Alarm Lifecycle](alarm-lifecycle.md) — wake-up delivery guarantees.
