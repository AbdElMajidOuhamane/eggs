---
title: Troubleshooting
description: Diagnose startup, hatch, auth, S3, alarm, hibernation, and deploy failure modes.
type: how-to
audience: competent users
---

# Troubleshooting

This page lists failure modes and limitations that follow directly from the current implementation, with what to check and where to find exact reference details.

## Daemon Won't Start or Build Issues

- **`io_uring unavailable`**: On Linux the default binary uses `io_uring`. Use the Linux `epoll` release binary, or pass `--security-opt seccomp=seccomp-iouring.json` in Docker. There is no runtime fallback.
- **Argument errors**: Unknown flags, missing flag values, invalid numbers, duplicate apps, or too many apps print a short `error:` line with a `hint: run '<cmd> --help' ...` message and exit `1`. Deploy also errors if `--entry` is missing.
- **`--help`**: Exits immediately after printing usage; arguments after `--help` are not parsed.

See [CLI Flags](../reference/api-and-cli.md#cli-flags-eggs) for accepted syntax and defaults.

## Hatch and Request Failures

| Symptom | Likely Cause / What the Code Does |
|---|---|
| `500 {"error":"failed to hatch egg"}` | `spawnProcess` failed: missing `ff`, bad entry/boot path, directory permission issue, S3 error during lease/pull, or lease write failure. Check `egg_hatch_error` JSONL event and `ff` stderr output. |
| `504 {"error":"egg failed to hatch in time"}` | The loopback port did not become connectable within `HATCH_TIMEOUT_MS` (5000 ms, checked every 1 ms via `hatch_timer`). The process is sent `SIGKILL` and the slot is cleared. Common causes: `ff` failed to import the entry or boot script, port conflict in `--base-port..--base-port+127`, or caps too tight. |
| `502 {"error":"egg crashed during hatch"}` | The Egg process exited before its loopback port became connectable. Check `egg_crash` and interleaved `ff` stderr for import, permission, or runtime errors. |
| `502 {"error":"empty response from egg"}` / connect/write/read errors | The Egg process died or closed without sending a complete response, or peer/upstream connection failed. Check interleaved `ff` stderr. |
| `503 {"error":"egg is hibernating, retry shortly"}` | The slot is still `hibernating` while the old process exits and is reaped by the 100 ms sweep. Retry shortly; the next request will hatch a fresh process. |
| `503 {"error":"max eggs capacity reached"}` | All `MAX_EGGS` (128) slots are non-free. Idle warm Eggs eventually hibernate; manual hibernate requires zero `in_flight`. |
| `431 {"error":"headers too large"}` | Request head is still incomplete when the 32 KB read buffer fills. |
| `413 {"error":"request body exceeds max limit"}` | `Content-Length` is greater than 4 MB. |
| `413 {"error":"request head exceeds forward buffer"}` | Rewritten request head/initial body did not fit in the 64 KB write buffer. |
| `400 {"error":"invalid http request"}` | Malformed HTTP/1.1 head, unsupported version format, or `Transfer-Encoding: chunked`. Only `Content-Length` request bodies are supported. |
| `400 {"error":"unexpected EOF in request body"}` | Client disconnected before the streamed request body's `Content-Length` bytes were received. |
| `508 {"error":"cross-node forwarding loop"}` | Request already had `X-Eggs-Forwarded: 1`, yet this node still saw an active remote lease owned by another node. |
| `404` for an app route | Unknown app name, invalid Egg ID/app name, or malformed route. |

- **Host environment variables aren't visible inside Eggs**: `--allow-env` is fixed to `EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR`, and the daemon only forwards those plus `FF_WATCH_PARENT` and `PATH` to child processes. Secrets (such as API keys) cannot be passed via arbitrary environment variables.

See [Proxy and Control Status Codes](../reference/api-and-cli.md#proxy-control-status-codes) for the complete status table.

## Admin Auth

- `--admin-token` only checks `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, and alarm control routes.
- `/_eggs/health`, Egg routes (`/eggs/...`, `/apps/...`), and unmatched routes are not protected by `--admin-token`.
- Header must be `Authorization: Bearer <token>`; token length must be 1..256 and match exactly.

## S3, R2, and MinIO Issues

- **S3 features inactive**: Both `--s3-endpoint` and `--s3-bucket` must be set. `--backup-ms` alone does nothing.
- **No signing / `403`**: SigV4 is added only when **both** `--s3-access-key` and `--s3-secret-key` are set.
- **TLS failures**: CA bundle loading is skipped and verification disabled with `--s3-insecure-tls`. Otherwise the system CA bundle is loaded and the endpoint hostname is verified.
- **Endpoint URL parsing**: Only `http://host[:port]` / `https://host[:port]` is used; URL paths are ignored. The bucket is always part of the path (`/<bucket>/...`).
- **Stale active lease blocks hatching**: A `lease.json` with `"state":"active"` for another node always causes forwarding to that node's `addr`. There is no lease TTL or automatic reclamation in `eggs`. If a node dies leaving an active lease, requests will keep forwarding to its old address (`502` on connect failure) until you manually update/delete the remote lease object (for example set `state` to `hibernated` or remove `lease.json`).
- **Snapshot upload size**: Files larger than 32 MB fail with `SnapshotTooLarge`; post-hibernate push failures are logged as `s3_push_error` and not retried.
- **Only `egg.db` is synced**: `-wal` and `-shm` are never uploaded. Periodic backups run `PRAGMA wal_checkpoint(PASSIVE)` fire-and-forget and immediately upload `egg.db`; `PASSIVE` does not guarantee the WAL has been fully merged, so use normal hibernation for a full `TRUNCATE` checkpoint or your own DB handling if you need strict durability.
- **Hatch S3 error cleanup**: If a remote lease was acquired but snapshot pull or `ff` spawn then fails, the request returns `500`; the just-written active lease is not released by that error path, so the stale-lease behavior above can apply.

See [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md) and [Sync State with S3](sync-state-with-s3.md).

## Alarms

- **Alarms don't fire while Egg is hibernating**: If a due alarm is popped while the slot is in `hibernating` state, the code discards that alarm. Once the slot is reaped, new alarms can hatch the Egg as usual.
- **`ctx.cancelAlarm()` may not stop a sweep-observed alarm**: it only removes `alarm.txt`. `AlarmTable` entries already populated by the 100 ms sweep are not removed when the file disappears. Use `DELETE /_eggs/alarm/<id>` (or the app variant) to cancel both.
- **Control-API alarms for never-hatched Eggs are memory-only**: they are not written to disk until the Egg has a resident slot/egg directory, are not replicated to S3, and disappear on daemon restart.
- **Dispatch is at-most-once**: `alarms_fired_total` increments when popped; internal `POST /__eggs/alarm` failures are logged by the bootstrapper and not retried. At most 16 due alarms are processed per 100 ms sweep.
- **Only warm/hatching/free Eggs get alarms**: if another node owns the lease, or slot allocation/spawn fails, the popped alarm is dropped.

See [Alarm Lifecycle](../explanation/alarm-lifecycle.md) and [Schedule and Handle Alarms](schedule-alarms.md).

## Hibernation and Database Cautions

- Do not call `ctx.db.close()` in handlers. The bootstrapper owns the database lifetime.
- If `onHibernate(ctx)` throws, the bootstrapper logs `egg_boot: hibernate error`, skips `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()`, and still exits `0` after 5 ms. The daemon may then upload an un-checkpointed `egg.db`.
- If the Egg process does not exit within 2 seconds of `/__eggs/hibernate`, the daemon sends `SIGKILL`, counts it as a crash, and skips the post-hibernate S3 push/remote lease release path.
- Open WebSockets count as `in_flight`. They prevent idle hibernation and deploy reloads until they close.

## Deploy

- `eggs deploy` does not upload files. `--entry` is validated by the **daemon** relative to the daemon's CWD; a relative path that only exists on the CLI machine/current directory will return `404 {"error":"entry file not found"}`.
- The CLI rejects `https://` targets. Put TLS termination in front and deploy over a local HTTP tunnel/loopback if needed.
- Query parameter values are not URL-encoded by `eggs deploy`, and the daemon's query parser does not URL-decode either. Avoid `&`, spaces, and other URL-special characters in entry paths sent via deploy (and verify that the literal path exists on the daemon).
- `app` defaults to `default` if omitted; the daemon still validates that the entry exists before applying the reload.

See [Deploy New Code](deploy-new-code.md).

## Internal Endpoints

`eggs` forwards the rewritten path to the Egg. The bootstrapper handles `/__eggs/health`, `/__eggs/checkpoint`, `/__eggs/alarm`, and `/__eggs/hibernate` before calling your `fetch`. These routes are not protected by `--admin-token`, and Egg routes themselves are public unless you restrict them at a reverse proxy. If untrusted clients can reach Egg paths, avoid relying on `/__eggs/*` being hidden.

See [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md).
