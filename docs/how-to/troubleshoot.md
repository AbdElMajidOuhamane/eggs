---
title: Troubleshooting
description: Diagnose startup, hatch, auth, S3, alarm, hibernation, migration, and deploy failure modes.
type: how-to
audience: competent users
---

# Troubleshooting

This page lists failure modes and limitations that follow directly from the current implementation, with what to check and where to find exact reference details.

## Daemon Won't Start or Build Issues

- **`io_uring unavailable`**: On Linux the default binary uses `io_uring`. Use the Linux `epoll` release archive (`eggs-linux-<arch>-epoll.tar.gz`), or pass `--security-opt seccomp=seccomp-iouring.json` in Docker. There is no runtime fallback.
- **Argument errors**: Unknown flags, missing flag values, invalid numbers, duplicate apps, or too many apps print a short `error:` line with a `hint: run '<cmd> --help' ...` message and exit `1`. Deploy also errors if `--entry` is missing.
- **`--help` / `--version`**: Both exit immediately after printing; arguments after `--help` or `--version` are not parsed. `eggs version` (as the first argument) prints the same version line. Use `eggs --version` when reporting startup issues.
- **Fairyfly `ff` not found or invalid**: Startup resolves `ff` from `PATH`, the directory containing the `eggs` binary, then `~/.local/bin/ff`, validating each with `ff --version`. On standalone builds (`+embedded-ff` in `eggs --version`), if no valid host `ff >= 0.6.0` is found, `eggs` falls back automatically to extracting its embedded `ff` into `~/.cache/eggs/ff-<hash16>` (or `<data_dir>/.runtime/ff-<hash16>` when `HOME` is unset/unwritable). On slim builds, errors look like:
  - `error: Fairyfly runtime 'ff' not found (checked PATH, next to eggs, and ~/.local/bin/ff)` — install `ff` (the printed curl hint), use a standalone build, or pass `--ff-bin <path>`.
  - `error: '<path>' is not a valid Fairyfly runtime (failed 'ff --version' check)` — the binary is not Fairyfly or `--version` did not print `ff <x.y.z>`.
  - `error: Fairyfly runtime '<path>' is vX.Y.Z, but eggs requires >= v0.6.0` — upgrade `ff`, or pass a newer binary with `--ff-bin`.
  Candidate directories, non-executable files, unrelated binaries, and old versions are skipped during auto-detection; explicit `--ff-bin` disables all fallbacks (including embedded `ff`).
- **`eggs upgrade` failures**:
  - `error: no releases published for <repo>` — GitHub returned 404 for `releases/latest` (no release tag published yet).
  - `error: --require-sig requires --pubkey <64-hex> or EGGS_RELEASE_PUBKEY` — supply a 32-byte hex Ed25519 public key or omit `--require-sig`.
  - `error: invalid EGGS_REPO value ...` — `EGGS_REPO` must be `owner/repo` with valid characters and no `..`.
  - `error: upgrade verification failed: ChecksumMismatch` / `ChecksumMissing` / `SignatureMissing` / `SignatureVerificationFailed` — download failed integrity or signature verification; the existing binary is left untouched.
- **Bootstrappers / pool/zygote mode startup**: The process bootstrapper (`runtime/egg_boot.js`) and pool worker (`runtime/egg_pool_worker.js`) are embedded in the binary and written to `<data_dir>/.runtime/` at startup, so they do not need to exist in the CWD. Only when passing custom `--boot-js` / `--pool-boot-js` paths must those files exist relative to the daemon's CWD (or be absolute); standby zygotes and pool workers resolve them with `resolvePathStrict` and fail closed if the script or entry path is missing. If materialization fails (for example an unwritable `--data-dir`), startup fails.

See [CLI Flags](../reference/api-and-cli.md#cli-flags-eggs) for accepted syntax and defaults.

## Hatch and Request Failures

| Symptom | Likely Cause / What the Code Does |
|---|---|
| `500 {"error":"failed to hatch egg"}` | `spawnProcess`/pool hatch/zygote activation failed: missing `ff`, bad entry/boot path, directory permission issue, S3 error during lease/pull, invalid/corrupt snapshot, or lease write failure. Check `egg_hatch_error` JSONL event and `ff` stderr output. |
| `504 {"error":"egg failed to hatch in time"}` | The Egg did not become ready within `HATCH_TIMEOUT_MS` (5000 ms, checked every 1 ms via `hatch_timer` in process mode; worker/zygote readiness use the same timeout). The process is sent `SIGKILL` and the slot is cleared. Common causes: `ff` failed to import the entry or boot script, port conflict in `--base-port..--base-port+127` (or zygote/pool port ranges), or caps too tight. |
| `502 {"error":"egg crashed during hatch"}` | The Egg process exited before its loopback port became ready. Check `egg_crash` and interleaved `ff` stderr for import, permission, or runtime errors. |
| `502 {"error":"egg process exited"}` | A process exited while connections were still attached to its slot (or an attached process was reaped unexpectedly); affected waiting clients get this error and other connections close. Check `egg_crash`/`ff` stderr. |
| `502 {"error":"pool worker exited"}` | In `--isolation=pool`, the shared `ff` worker process died while serving an Egg; affected slots are cleared and `crashes_total` increments. |
| `502 {"error":"peer not allowed"}` / `{"error":"peer address forbidden"}` | Peer forward destination is not in the `--allow-peer` allowlist (and is not a `--region-peer` target), or resolved to a forbidden IP range (`0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3`, `::`, `fe80::/10`, `ff00::/8`, or IPv4-mapped equivalent). Add `--allow-peer <host:port>` or check the lease `addr`. |
| `502 {"error":"empty response from egg"}` / `invalid response from egg` / connect/write/read errors | The Egg process died or closed without sending a complete/valid response head, or peer/upstream connection failed. Check interleaved `ff` stderr. |
| `503 {"error":"egg is hibernating, retry shortly"}` | The slot is still `hibernating` while the old process exits and is reaped by the 100 ms sweep. Pool-mode hibernate clears synchronously. Retry shortly; the next request will hatch a fresh process/context. |
| `503 {"error":"max eggs capacity reached"}` | All `MAX_EGGS` (128) slots are non-free. Tune `--max-active-eggs` to let idle warm Eggs be evicted earlier; manual hibernate requires zero `in_flight`. |
| `503 {"error":"egg lease fenced"}` | S3 lease renewal lost CAS or the lease TTL expired; the slot was fenced and cleared. Inspect `egg_lease_fenced` (`reason`: `ttl_expired`/`cas_conflict`) and retry. |
| `507 {"error":"max stored eggs quota exceeded"}` | `--max-stored-eggs` is set and hatching a new Egg ID would exceed the per-app directory count (existing Egg IDs are always allowed). Raise the cap, remove stale Egg directories, or use fewer IDs. The `egg_hatch_error` event reports `StorageQuotaExceeded`. |
| `431 {"error":"headers too large"}` | Request head is still incomplete when the 32 KB read buffer fills. |
| `413 {"error":"request body exceeds max limit"}` | `Content-Length` is greater than 4 MB. |
| `413 {"error":"request head exceeds forward buffer"}` | Rewritten request head/initial body did not fit in the 64 KB write buffer. |
| `400 {"error":"invalid http request"}` | Malformed HTTP/1.1 head, invalid method or header characters, absolute-form target (`http://...`), control/non-ASCII bytes, raw or percent-encoded `..` traversal, malformed `%` escape, duplicate `Content-Length`, or any `Transfer-Encoding` header. Only origin-form targets and `Content-Length` request bodies are supported. |
| `400 {"error":"unexpected EOF in request body"}` | Client disconnected before the streamed request body's `Content-Length` bytes were received. |
| `403 {"error":"admin token required on non-loopback host"}` / `{"error":"cross-origin control request blocked"}` | Any protected control route (stats, metrics, list, deploy, hibernate, alarm, migrate) called without `--admin-token` while bound to a non-loopback `--host`, or with any non-empty `Origin` / `Sec-Fetch-Site: cross-site` header. Set `--admin-token` or bind loopback. |
| `508 {"error":"cross-node forwarding loop"}` | Request already had `X-Eggs-Forwarded: 1`, yet this node still saw an active remote lease owned by another node. |
| `404` for an app route | Unknown app name, invalid Egg ID/app name, malformed route, or an Egg route whose forwarded path normalizes to `/__eggs`/`/__eggs/*` (percent-decoded, repeated leading slashes collapsed, case-insensitive; see [internal-path blocking](../reference/api-and-cli.md#routing-forwarding--http-behavior)). |
| `409` on migrate | Egg is not `warm` or still has `in_flight > 0`; wait for it to become idle warm. |
| Request stall/timeout | Client request heads time out after 10 s idle or 10 s total from the first byte (15 s for idle keep-alive sockets); in-progress body/upstream/response/parking I/O times out after 30 s (`BODY_IO_TIMEOUT_MS`). |

- **Host environment variables aren't visible inside Eggs**: In process mode `--allow-env` is fixed to `EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR,EGG_INTERNAL_TOKEN`, and the daemon only forwards those plus `FF_WATCH_PARENT` and `PATH` to child processes. Secrets (such as API keys) cannot be passed via arbitrary environment variables. Zygote/pool workers use narrower env allowlists (`EGG_STANDBY,EGG_PORT,EGG_ENTRY,FF_READY_FD,...` / `EGG_PORT,EGG_ENTRY,EGG_DIR,...`).

See [Proxy and Control Status Codes](../reference/api-and-cli.md#proxy--control-status-codes) for the complete status table.

## Admin Auth

- `--admin-token` checks `/_eggs/stats`, `/_eggs/metrics`, `/_eggs/list`, `/_eggs/deploy`, hibernate, alarm, and migrate control routes (both default-app and `/apps/<app>/...` variants).
- `/_eggs/health`, Egg routes (`/eggs/...`, `/apps/...`, `X-Egg-Id`), and unmatched routes are not protected by `--admin-token`.
- Without `--admin-token`, **all** protected control routes — including read-only stats, metrics, and list — require a loopback bind host (`127.0.0.1`/`localhost`/`::1`) and reject requests with any non-empty `Origin` or `Sec-Fetch-Site: cross-site` (`403`). With `--admin-token` set, only the bearer token is checked (Origin/Sec-Fetch restrictions are skipped).
- Header must be `Authorization: Bearer <token>`; the scheme is case-insensitive, token length must be 1..256, and token bytes are compared with a constant-time XOR loop after a length check.

## S3, R2, and MinIO Issues

- **S3 features inactive**: Both `--s3-endpoint` and `--s3-bucket` must be set. `--backup-ms` alone does nothing.
- **Node ID changes across restarts**: When S3 is enabled and `--node-id` is not passed explicitly, a random `node-<8 hex>` ID is generated each startup. Pass `--node-id` for stable identity and lease ownership tests.
- **No signing / `403`**: SigV4 is added only when **both** `--s3-access-key` and `--s3-secret-key` are set.
- **TLS failures**: CA bundle loading is skipped and verification disabled with `--s3-insecure-tls`. Otherwise the system CA bundle is loaded and the endpoint hostname is verified.
- **Endpoint URL parsing**: Only `http://host[:port]` / `https://host[:port]` is used; URL paths are ignored. The bucket is always part of the path (`/<bucket>/...`).
- **Lease TTL and fencing**: New leases include `region` and `expires_ms` (`LEASE_TTL_MS = 60 s`) and are renewed every `LEASE_RENEW_MS = 20 s` with `If-Match`. A `412`/`409` conflict or TTL expiry fences the Egg (`egg_lease_fenced`, `eggs_lease_fences_total`). Expired leases are ignored by peer-owner checks, so a dead node is reclaimable after the TTL. Legacy `lease.json` objects without `expires_ms` have no TTL and can still block hatching until you manually update/delete them (for example set `state` to `hibernated` or remove `lease.json`).
- **Snapshot upload/pull validation**: Files larger than 32 MB fail with `SnapshotTooLarge`; post-hibernate push failures are logged as `s3_push_error` and not retried. Snapshot pulls require the SQLite header magic; WAL segments must pass header/frame checksum validation and exact-length validation, otherwise local WAL sidecars are discarded and the base snapshot is used.
- **WAL vs full snapshot backups**: Periodic backups first try shipping a WAL delta to `wal/<base_epoch>/<seq>.wal` and updating `manifest.json`; otherwise they checkpoint (`PASSIVE`) and upload full `egg.db`, which writes `snapshot.json` (`{"epoch":N}`) and resets the manifest to `wal_seq: 0`. `egg.db-wal` and `egg.db-shm` files are never uploaded directly. On pull, WAL replay is skipped if the manifest `base_epoch` is older than `snapshot.json`'s epoch or `>= current lease epoch`; at most `MAX_WAL_SEGMENTS` (128) segments are fetched and their combined size must stay within 32 MB. Only the full-snapshot path depends on `PASSIVE` checkpointing; normal hibernation performs `PRAGMA wal_checkpoint(TRUNCATE)`.
- **ETag / conditional header validation**: S3 response `ETag` values are stored only if 1..128 non-space printable ASCII bytes (`0x21`–`0x7e`); invalid values are ignored. Invalid ETags supplied for `If-Match`/`If-None-Match` fail the request with `HttpError`. Peer lease `addr` hosts are validated and must not contain controls, spaces, non-ASCII bytes, `/`, `@`, `?`, `#`, or `\`.
- **Hatch S3 error cleanup**: If a remote lease was acquired but snapshot pull or `ff` spawn/activation then fails, the request returns `500`; the error path does not release the just-written lease. New leases expire automatically after 60 s (`LEASE_TTL_MS`), after which another node can acquire it.
- **Migration needs shared S3**: `POST /_eggs/migrate/<id>?region=<name>` only flushes/releases/hibernates the Egg and pushes state when S3 is enabled; `to=` is parsed but not used for outbound transfer. Without S3, state is not moved between nodes.
- **Peer forwarding rejected**: If lease owner or region peer forwarding returns `502 peer not allowed` or `peer address forbidden`, check `--allow-peer` (exact host:port must match, or the target must be a `--region-peer`; max 16 entries), the lease's advertised `addr`/`--advertise-addr`, and ensure it is not in a forbidden IP range (`0.0.0.0/8`, `169.254.0.0/16`, `224.0.0.0/3`, `::`, `fe80::/10`, `ff00::/8`, or IPv4-mapped equivalent).

See [S3 Leases and Snapshots](../explanation/s3-leases-and-snapshots.md) and [Sync State with S3](sync-state-with-s3.md).

## Alarms

- **Alarms don't fire while Egg is hibernating**: If a due alarm is popped while the slot is in `hibernating` state, the code discards that alarm. Once the slot is reaped, new alarms can hatch the Egg as usual.
- **`ctx.cancelAlarm()` may not stop a sweep-observed alarm**: it only removes `alarm.txt` and does not remove remote `alarm.json`. `AlarmTable` entries already populated by the 100 ms sweep are not removed when the file disappears. Use `DELETE /_eggs/alarm/<id>` (or the app variant) to cancel the in-memory entry, local file, and S3 object.
- **Control-API alarms and S3**: With S3 enabled, `alarm.json` is the single durable source of truth: control-API `POST`/`DELETE` skip local `alarm.txt` and write/delete `alarm.json`, while `ctx.setAlarm` writes local `alarm.txt` which the 100 ms warm sweep, hibernation reap, and migration replicate to `alarm.json` and delete locally (cold hatch and `.owned_by_peer` also clear any stale local `alarm.txt`). Remote alarms are discovered by a periodic `ListObjectsV2` scan (`--alarm-scan-ms`, default 5000, `0` disables; up to 32 keys per scan, skipping apps not registered on the node) and on hatch warm-up. Without S3, control-API alarms for never-hatched Eggs are memory-only and disappear on daemon restart.
- **`in_ms` clamping**: Missing/invalid/negative `in_ms` becomes `0`; values above `MAX_ALARM_DELAY_MS` (365 days) are capped.
- **Dispatch is at-most-once**: `alarms_fired_total` increments when popped; internal `POST /__eggs/alarm` failures are logged by the bootstrapper and not retried. At most 16 due alarms are processed per 100 ms sweep.
- **Only warm/hatching/free Eggs get alarms**: if another node owns the lease, or slot allocation/spawn fails, the popped alarm is dropped.

See [Alarm Lifecycle](../explanation/alarm-lifecycle.md) and [Schedule and Handle Alarms](schedule-alarms.md).

## Hibernation and Database Cautions

- Do not call `ctx.db.close()` in handlers. The bootstrapper/pool worker owns the database lifetime.
- If `onHibernate(ctx)` throws, the bootstrapper logs `egg_boot: hibernate error`, skips `PRAGMA wal_checkpoint(TRUNCATE)` + `db.close()`, and still exits `0` after 5 ms. The daemon may then upload an un-checkpointed `egg.db`.
- If the process does not exit within 2 seconds of `/__eggs/hibernate`, the daemon sends `SIGKILL`, counts it as a crash, and skips the post-hibernate S3 push/remote lease release path. Pool-mode hibernation closes the per-Egg context synchronously without waiting for process exit; LRU context eviction in a worker also does not call `onHibernate`.
- Open WebSockets/SSE streams count as `in_flight` and prevent idle hibernation and deploy reloads until they close. With `--ws-hibernate-ms > 0`, idle tunnels/SSE streams are parked (upstream closed, `in_flight` released, local pong/SSE keepalive), then wake/reconnect when data or an Egg wake occurs; if reconnect fails the client connection is closed.

## Deploy

- `eggs deploy` does not upload files. `--entry` is validated by the **daemon** relative to the daemon's CWD; a relative path that only exists on the CLI machine/current directory will return `404 {"error":"entry file not found"}`.
- The CLI rejects `https://` targets. Put TLS termination in front and deploy over a local HTTP tunnel/loopback if needed.
- Query parameter values are not URL-encoded by `eggs deploy`, and the daemon's query parser does not URL-decode either. Avoid `&`, `?`, `#`, `%`, spaces, and control/non-ASCII characters in entry paths sent via deploy (the request-line validator rejects spaces/control/non-ASCII bytes with `400`; verify that the literal path exists on the daemon).
- `app` defaults to `default` if omitted; the daemon still validates that the entry exists before applying the reload.
- Deploy invalidates standby zygotes and pool workers for the target app in addition to rolling existing warm/hatching Egg slots.

See [Deploy New Code](deploy-new-code.md).

## Internal Endpoints

`eggs` forwards the rewritten path to the Egg after stripping client `X-Eggs-Internal-Token` and `X-Eggs-Forwarded`; any Egg route whose forwarded path normalizes to `/__eggs` or `/__eggs/*` (percent-decoded, repeated leading slashes collapsed, case-insensitive; malformed escapes blocked too) is rejected with `404`. Both `runtime/egg_boot.js` and `runtime/egg_pool_worker.js` require `X-Eggs-Internal-Token` matching the per-process random token on their internal routes (`/__eggs/health`, `/__eggs/checkpoint`, `/__eggs/alarm`, `/__eggs/hibernate`, plus `/__eggs/activate` in the process-mode bootstrapper; missing/wrong token → `403 "forbidden"`), compared in constant time. These internal routes are separate from `--admin-token`; Egg routes themselves are still public unless you restrict them at a reverse proxy.

## Request and Keep-Alive Hardening

- **Malformed HTTP**: invalid methods, absolute-form targets, control/non-ASCII characters, raw/percent-encoded `..` traversal, malformed `%` escapes, duplicate `Content-Length`, and any `Transfer-Encoding` return `400`.
- **Keep-alive**: direct responses are kept alive only when the request had no unread body or trailing bytes and reuse count is below 4096; otherwise `eggs` returns `Connection: close`. Early parse errors (`400`/`413`/`431`) always close. Proxied framed responses reuse the client socket only under the same no-trailing-bytes condition and response `Connection` is not `close`; upstream sockets are pooled only for framed `Content-Length` responses from the same live slot generation.
- **Internal paths**: see [Internal Endpoints](#internal-endpoints); path obfuscation variants return `404` rather than reaching `/__eggs/*`.

See [Bootstrapper Endpoints](../reference/bootstrapper-endpoints.md).
