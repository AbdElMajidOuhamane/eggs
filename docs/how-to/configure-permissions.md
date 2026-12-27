---
title: Configure Permissions and Sandboxing
description: Scope outbound network access, secrets, resource caps, Linux sandboxing, zygotes, and pool isolation.
type: how-to
audience: competent users
---

# Configure Permissions and Sandboxing

This guide shows how to control what an Egg process can read, write, and reach over the network, how to run the Linux sandbox, and how zygote/pool modes change the isolation boundary.

**Prerequisites:** a working `eggs` daemon. See [Getting Started](../tutorials/getting-started.md).

## 1. Understand the Defaults

In the default `process` isolation mode, each Egg process is spawned with deny-by-default Fairyfly permissions:

```text
ff
  --allow-read=<egg_dir>,<entry_dir>,<boot_dir>
  --allow-write=<egg_dir>
  --allow-net=127.0.0.1:<port>[,<--allow-net scope>]
  --allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN
  --max-heap=<max_heap>
  --max-stack=<max_stack>
  --cpu-budget=<cpu_budget_ms>
  --max-log-bytes=<max_log_bytes>
  --max-connections=<max_connections>
  [--worker-heap=<worker_heap>]
  [--wall-timeout=<wall_timeout_ms>]
  [--deny-net=<hosts>]
  [--deny-private-net]
  [--simple-sandbox]   # Linux only, unless --no-sandbox
  <boot_js>
```

The child environment contains only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `EGG_INTERNAL_TOKEN`, `FF_WATCH_PARENT=<eggs_pid>`, and `PATH` (if present on the daemon). `stdin` is ignored; `stdout`/`stderr` are inherited from the daemon. `EGG_INTERNAL_TOKEN` is a random per-process 32-hex-character token used to authenticate daemon↔Egg internal endpoints; clients cannot supply it (the daemon strips `X-Eggs-Internal-Token` on forwards and blocks `/__eggs/*` via Egg routes).

By default, `<boot_js>` is the embedded process bootstrapper materialized to `<data_dir>/.runtime/egg_boot.js`, and `<boot_dir>` is `<data_dir>/.runtime` (the same directory holds the materialized `egg_pool_worker.js` in pool mode). If you override `--boot-js` or `--pool-boot-js`, that custom file's directory becomes `<boot_dir>` instead.

By default, Eggs can only bind/connect to their own loopback port (`127.0.0.1:<port>`).

## 2. Allow Outbound Network Access

To let an Egg call external APIs with `fetch(...)`, pass `--allow-net=<scopes>` when starting `eggs`:

```sh
eggs --entry my_egg.js --allow-net=api.example.com:443 --deny-private-net
```

`--allow-net` scopes are appended to the single `--allow-net=127.0.0.1:<port>,<scopes>` argument. Add `--deny-private-net` to block private network ranges while still allowing the declared scopes, or `--deny-net <hosts>` to forward `--deny-net=<hosts>` to every Egg/worker process.

For agent-to-agent delegation over the daemon's own loopback, include the daemon address:

```sh
eggs --entry agent.js --allow-net api.openai.com:443,127.0.0.1:8787
```

**Success check:** an Egg whose `fetch` target is not listed in `--allow-net` fails inside the Egg; adding the target scope lets the request through.

## 3. Keep Secrets Out of Egg Environments

The `--allow-env` allowlist is fixed to the `EGG_*` variables above; arbitrary host environment variables (such as `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of Egg code:

- Route outbound LLM/API calls through a local proxy or gateway that you allow via `--allow-net`, or
- Pass scoped per-request tokens in headers from your caller.

See [AI Agent Architecture](../explanation/ai-agent-architecture.md#secrets-and-environment-isolation) for the rationale.

## 4. Enable or Disable Linux Sandboxing

On Linux, `eggs` passes Fairyfly's `--simple-sandbox` (Landlock LSM + seccomp-bpf) by default. `--no-sandbox` disables it. On non-Linux hosts, `--simple-sandbox` is never passed; permission flags and resource caps are still used.

In Docker, the default seccomp profile can block `io_uring_setup`. Run with the provided profile so `io_uring` and Landlock/seccomp-bpf both work:

```sh
docker run --rm --security-opt seccomp=bench/vs-workerd/seccomp-iouring.json ...
```

Alternatively, use the Linux `epoll` release binary. There is no runtime fallback: if an `io_uring` build is rejected by the kernel or sandbox, `eggs` prints `eggs: io_uring unavailable; rebuild with -Dio_uring=false for epoll` and exits.

## 5. Tune Resource Caps

Pass-through flags control per-Egg limits: `--max-heap`, `--worker-heap` (optional worker heap), `--max-stack`, `--cpu-budget`, `--wall-timeout` (per-request wall-clock timeout, `0` disables, max 3600000 ms), `--max-log-bytes`, and `--max-connections`. See [API & CLI Reference](../reference/api-and-cli.md#cli-flags-eggs) for defaults and validation rules.

## 6. Understand Zygote and Pool Isolation Scopes

Two optional modes trade some process isolation for faster hatches or lower memory:

- **Standby zygotes (`--zygote-pool <n>`, process mode):** `eggs` pre-spawns up to `<n>` (max 32) pending `ff` processes per app (64 total across the node). Standby processes are launched with `--allow-env=EGG_STANDBY,EGG_PORT,EGG_ENTRY,EGG_INTERNAL_TOKEN,FF_READY_FD,FF_WATCH_PARENT` and `--allow-read`/`--allow-write` scoped to the **app's eggs directory** so they can later be activated for any Egg in that app. Activation opens only the target Egg's DB after the daemon sends the validated `/__eggs/activate` request. The startup banner shows `scope per-app eggs directory`.
- **Pool isolation (`--isolation=pool --pool-workers <n>`):** Eggs are multiplexed into up to 16 shared `ff` worker processes (hash of app+Egg ID modulo `--pool-workers`, max 64 contexts per worker in `runtime/egg_pool_worker.js`). Each Egg still has its own SQLite DB/`ctx`/lease and is isolated at the application data level, but multiple Eggs share one process address space and module globals. Sandbox flags are applied per worker, and read/write permission covers the app's eggs directory. Pool mode is opt-in; use the default `process` mode when untrusted tenants require OS process isolation.

See [Architecture](../../ARCHITECTURE.md) for the exact argv/env for both modes.

## Related

- [API & CLI Reference](../reference/api-and-cli.md) — full flag table.
- [Egg Runtime API](../reference/egg-runtime-api.md) — the `EGG_*` context values and pool/zygote runtime notes.
- [How `eggs` Works](../explanation/how-eggs-works.md) — process-level isolation model.
- [Troubleshooting](troubleshoot.md) — permission and startup failures.
