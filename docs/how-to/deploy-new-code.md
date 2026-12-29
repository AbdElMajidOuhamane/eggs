---
title: Deploy New Code
description: Roll out a new app entry path with eggs deploy and verify warm Eggs reload cleanly.
type: how-to
audience: competent users
---

# Deploy New Code

This guide shows how to roll an app to a new entry file with `eggs deploy` while running Eggs hibernate and re-hatch with the new code.

**Prerequisites:** a running `eggs` daemon and the new entry file present on the daemon's machine.

## 1. Run the Deploy

```sh
eggs deploy \
  --target http://127.0.0.1:8787 \
  --app default \
  --entry ./v2.js \
  --token my-secret
```

**Success check:** the CLI prints `✓ deployed '<app>' → <target>` and exits `0`.

## 2. Know How Existing Eggs Reload

- `eggs deploy` sends `POST /_eggs/deploy?app=<app>&entry=<entry>` without URL-encoding. The daemon validates `entry` against its **own** current working directory.
- Only `http://` targets are accepted by the CLI.
- `app` defaults to `default`; unknown valid app names are registered until `MAX_APPS` (16 total including default) is reached.
- Standby zygotes for the app are invalidated immediately, and in `--isolation=pool` the app's worker processes are invalidated so new requests load the new entry.
- Reload behavior for the target app's non-free slots:
  - **Warm + `in_flight == 0`**: immediately transitioned to `hibernating` and sent `/__eggs/hibernate`.
  - **Warm + `in_flight > 0`**: marked `reload_pending`; it hibernates when in-flight requests (including open WebSockets) drain to `0`, and the next request re-hatches with the new entry path.
  - **Hatching**: marked `reload_pending`, counted as reloading, and hibernated once warm and idle/drained.
- The response includes the `reloading` count of warm/hatching slots touched. A `deploys_total` counter and `app_deploy` JSONL event are emitted.

## 3. Verify the Rollout

Watch the daemon logs for `app_deploy`, `egg_zygote_claim`, and `egg_hibernate`, or scrape metrics:

```sh
curl -s -H "Authorization: Bearer my-secret" http://127.0.0.1:8787/_eggs/metrics | grep eggs_deploys_total
```

**Success check:** the next request to a previously warm Egg hatches with the new entry path.

## Common Pitfalls

- `--entry` is validated by the **daemon** relative to the daemon's CWD; a path that only exists on the CLI machine returns `404 {"error":"entry file not found"}`.
- The CLI rejects `https://` targets. Put TLS termination in front and deploy over a local HTTP tunnel or loopback if needed.
- Query parameters are not URL-encoded or decoded. Avoid `&`, spaces, and other URL-special characters in entry paths sent via deploy.
- Deploy is a protected control route: without `--admin-token` it is only allowed when the daemon binds to a loopback host and the request has no non-empty `Origin` header and no `Sec-Fetch-Site: cross-site`; otherwise it returns `403`.

## Related

- [API & CLI Reference](../reference/api-and-cli.md#post-_eggsdeploy) — exact deploy endpoint and CLI flag details.
- [Observe and Monitor](observe-and-monitor.md) — logs, metrics, and live Egg state.
- [Troubleshooting](troubleshoot.md#deploy) — deploy failure modes.
