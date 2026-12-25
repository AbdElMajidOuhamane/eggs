---
title: Build Multi-Agent Apps
description: Register specialist agent apps, call and coordinate agents, and run the pipeline safely in production.
type: how-to
audience: competent users
---

# Build Multi-Agent Apps

This guide shows how to run several specialist agent modules as named apps, invoke them by agent ID, let agents delegate to each other, and tune the deployment for production.

**Prerequisites:** a working agent module. Follow [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) first.

## 1. Register Specialist Agent Bundles

Register specialist agent bundles with `--app`, allow outbound LLM + agent-to-agent scopes via `--allow-net`, and tune `--idle-ms` for how long warm agents stay resident between turns:

```sh
eggs \
  --host 0.0.0.0 --port 8787 \
  --entry agent.js \
  --app researcher=agents/researcher.js \
  --app coder=agents/coder.js \
  --allow-net api.openai.com:443,127.0.0.1:8787 \
  --idle-ms 120000 \
  --admin-token "$EGGS_ADMIN_TOKEN"
```

**Success check:** the startup card lists `default`, `researcher`, and `coder`.

## 2. Invoke and Coordinate Agents

```sh
# Chat with agent "user-42" (hatches on demand)
curl -s -X POST -H "Content-Type: application/json" \
  -H "X-LLM-Token: $OPENAI_API_KEY" \
  http://127.0.0.1:8787/eggs/user-42/chat \
  -d '{"prompt":"Summarize my last 3 tasks"}'

# Call a specialist "researcher" agent for "task-7"
curl -s -X POST -H "Content-Type: application/json" \
  -H "X-LLM-Token: $OPENAI_API_KEY" \
  http://127.0.0.1:8787/apps/researcher/eggs/task-7/chat \
  -d '{"prompt":"Find Zig 0.17 release notes"}'

# Schedule a follow-up wake-up
curl -s -X POST -H "Content-Type: application/json" \
  http://127.0.0.1:8787/eggs/user-42/schedule \
  -d '{"delay_ms":300000}'
```

**Success check:** each agent ID returns its own conversation history, and the scheduled wake-up returns a `fireAt` timestamp.

## 3. Delegate Agent-to-Agent

Agent-to-agent delegation works over plain `fetch("http://127.0.0.1:8787/apps/coder/eggs/task-7/run")` as long as `127.0.0.1:8787` is included in `--allow-net`.

## 4. Run in Production

- **Secrets and environment isolation:** `eggs` intentionally runs every Egg with `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR` and only passes those variables plus `FF_WATCH_PARENT` and `PATH` into the child process. Arbitrary host environment variables (like `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of agent code, route outbound LLM calls through a local proxy/gateway allowed via `--allow-net` or pass scoped per-request tokens in headers.
- **Idle hibernation vs. slow LLM calls:** Active HTTP `fetch` requests and open WebSockets increment `in_flight`, so an Egg will **not** idle-hibernate while a request is in progress. Tune `--idle-ms` based on how long you want warm agents to stay in memory between turns (trading RAM against a few-millisecond cold hatch).
- **Linux Docker:** Run with `--security-opt seccomp=seccomp-iouring.json` so `io_uring` and `--simple-sandbox` (Landlock + seccomp-bpf) both work cleanly.
- **Multi-node scale:** Enable `--s3-endpoint`, `--s3-bucket`, `--node-id`, and `--advertise-addr` so agent SQLite state syncs to S3/R2 and requests transparently forward to the node holding that agent's lease. See [Sync State with S3](sync-state-with-s3.md) and [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md).

## Related

- [Build Your First AI Agent](../tutorials/build-your-first-ai-agent.md) — the single-agent tutorial.
- [AI Agent Architecture](../explanation/ai-agent-architecture.md) — why the isolation model fits agents.
- [Configure Permissions and Sandboxing](configure-permissions.md) — network scopes and sandbox flags.
- [Schedule and Handle Alarms](schedule-alarms.md) — alarm details and caveats.
