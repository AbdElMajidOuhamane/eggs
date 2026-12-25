---
title: Configure Permissions and Sandboxing
description: Scope outbound network access, secrets, resource caps, and Linux sandboxing for Eggs.
type: how-to
audience: competent users
---

# Configure Permissions and Sandboxing

This guide shows how to control what an Egg process can read, write, and reach over the network, and how to run the Linux sandbox.

**Prerequisites:** a working `eggs` daemon. See [Getting Started](../tutorials/getting-started.md).

## 1. Understand the Defaults

Each Egg process is spawned with deny-by-default Fairyfly permissions:

```text
ff <boot_abs>
  --allow-read=<egg_dir>,<entry_dir>,<boot_dir>
  --allow-write=<egg_dir>
  --allow-net=127.0.0.1:<port>[,<--allow-net scope>]
  --allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR
  --max-heap=<max_heap>
  --max-stack=<max_stack>
  --cpu-budget=<cpu_budget_ms>
  --max-log-bytes=<max_log_bytes>
  --max-connections=<max_connections>
  [--deny-private-net]
  [--simple-sandbox]   # Linux only, unless --no-sandbox
```

The child environment contains only `EGG_ID`, `EGG_PORT`, `EGG_DB`, `EGG_ENTRY`, `EGG_DIR`, `FF_WATCH_PARENT=<eggs_pid>`, and `PATH` (if present on the daemon). `stdin` is ignored; `stdout`/`stderr` are inherited from the daemon.

By default, Eggs can only bind/connect to their own loopback port (`127.0.0.1:<port>`).

## 2. Allow Outbound Network Access

To let an Egg call external APIs with `fetch(...)`, pass `--allow-net=<scopes>` when starting `eggs`:

```sh
eggs --entry my_egg.js --allow-net=api.example.com:443 --deny-private-net
```

`--allow-net` scopes are appended to the single `--allow-net=127.0.0.1:<port>,<scopes>` argument. Add `--deny-private-net` to block private network ranges while still allowing the declared scopes.

For agent-to-agent delegation over the daemon's own loopback, include the daemon address:

```sh
eggs --entry agent.js --allow-net api.openai.com:443,127.0.0.1:8787
```

**Success check:** an Egg whose `fetch` target is not listed in `--allow-net` fails inside the Egg; adding the target scope lets the request through.

## 3. Keep Secrets Out of Egg Environments

Arbitrary host environment variables (such as `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of Egg code:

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

Pass-through flags control per-Egg limits: `--max-heap`, `--max-stack`, `--cpu-budget`, `--max-log-bytes`, and `--max-connections`. See [API & CLI Reference](../reference/api-and-cli.md#cli-flags-eggs) for defaults and validation rules.

## Related

- [API & CLI Reference](../reference/api-and-cli.md) — full flag table.
- [Egg Runtime API](../reference/egg-runtime-api.md) — the `EGG_*` context values.
- [How `eggs` Works](../explanation/how-eggs-works.md) — process-level isolation model.
- [Troubleshooting](troubleshoot.md) — permission and startup failures.
