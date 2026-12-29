---
title: Build, Test, and Benchmark
description: Build the eggs binary, run unit/integration/security tests, fuzzers, coverage, examples verification, and benchmarks.
type: how-to
audience: competent users
---

# Build, Test, and Benchmark

This guide covers the development workflow for working on `eggs` itself: building, formatting, running unit and integration tests, fuzzing, measuring coverage, verifying all examples, and benchmarking. For using a prebuilt binary, see [Getting Started](../tutorials/getting-started.md).

**Prerequisites:**

- **Zig 0.17.1** (the version declared in `build.zig.zon`)
- **Fairyfly `ff` 0.6.0+** on `PATH`, next to `eggs`, or in `~/.local/bin/ff` (override with `--ff-bin`)
- `python3` for some integration tests and the benchmark harness
- Optional: `kcov` for `make cov`, Docker for Linux `io_uring`/seccomp testing
- macOS note: if `xcode-select` points at Command Line Tools, the `Makefile` exports `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` when present; `make doctor` prints toolchain diagnostics

## 1. Build the Binary

```sh
zig build -Doptimize=ReleaseFast
# -> zig-out/bin/eggs
```

Build options (`build.zig`):

| Option | Default | Effect |
|---|---|---|
| `-Doptimize=<mode>` | Zig default (`Debug`) | Use `ReleaseFast` for deployment (`ReleaseSafe` for fuzzers) |
| `-Dio_uring=<bool>` | `true` | On Linux, select `libxev.IO_Uring` (`true`) or `libxev.Epoll` (`false`); non-Linux uses the native `libxev` backend. There is no runtime fallback if `io_uring` is unavailable |
| `-Dstrip=<bool>` | `true` | Strip debug info from the installed `eggs` executable |
| `-Dembed-ff=<path\|auto>` | unset | Embed a Fairyfly (`ff`) binary inside `eggs` for standalone distribution (`auto` finds `ff` on `PATH` or `~/.local/bin/ff` for native targets) |

```sh
# Linux epoll build
zig build -Doptimize=ReleaseFast -Dio_uring=false

# Standalone build with an explicit ff binary
zig build -Doptimize=ReleaseFast -Dembed-ff=/path/to/ff

# Run without installing via the build run step
zig build run -- --entry examples/counter.js --port 8787

# Multi-stage Linux Docker image (debian:bookworm -> alpine:3.24, io_uring + embedded ff)
docker build -t eggs:local .
docker build --build-arg IO_URING=false -t eggs:epoll .   # epoll fallback
```

The `Makefile` wraps common tasks:

```sh
make build                  # zig build -Doptimize=ReleaseFast
make build-standalone       # fetch latest ff release (SHA-256 verified) & embed it
make build-standalone-local # zig build -Doptimize=ReleaseFast -Dembed-ff=auto
make install                # build and copy zig-out/bin/eggs to ~/.local/bin/eggs
make install-standalone     # build standalone binary and copy to ~/.local/bin/eggs
make uninstall              # remove ~/.local/bin/eggs
make fmt                    # zig fmt --check build.zig src/
make doctor                 # print OS, toolchain, zig, kcov, and ff diagnostics
```

**Success check:** `./zig-out/bin/eggs --version` prints `eggs 0.1.0 (<os>-<arch>)` and `make doctor` finds `ff` and `zig`.

## 2. Run Unit and Integration Tests

```sh
zig build test      # unit tests (src/unit_tests.zig -> all embedded tests)
make test           # build + zig build test + sh test/run.sh
make ci             # fmt + ReleaseFast build + unit + integration + fuzz smoke (ReleaseSafe & ReleaseFast)
```

Integration tests in `test/*.test.sh` are run by `test/run.sh` (each script has a timeout, default 60 s, override with `EGGS_TEST_TIMEOUT=120`). Each script starts the compiled `zig-out/bin/eggs` and a mock S3 server where needed:

| Script | Coverage |
|---|---|
| `daemon.test.sh` | Health, admin-token auth, counter hatch/wake/hibernate, stats, metrics, list, alarms |
| `migration.test.sh` | Multi-node leases, region affinity, HTTP/WebSocket forwarding, live migration, remote alarm discovery |
| `pool_mode.test.sh` | `--isolation=pool` multiplexing, per-Egg SQLite persistence and leases, hibernate/wake |
| `s3_wal_lease.test.sh` | S3 WAL shipping, manifest reset, lease fencing on CAS conflict (412), multi-node snapshot/WAL pull |
| `ws_hibernate.test.sh` | `--ws-hibernate-ms` WebSocket/SSE parking, local pong/keepalive, wake |
| `zygote_lru.test.sh` | Standby zygote claims and `--max-active-eggs` LRU eviction |
| `security.test.sh` | Keep-alive/request-smuggling guards, raw HTTP validation, internal-path obfuscation blocking, cross-origin control 403, `--max-stored-eggs` 507 quota |

**Success check:** `sh test/run.sh` ends with `all integration tests passed` (or run a single script with `sh test/daemon.test.sh`).

## 3. Run Fuzzers

Fuzzers are deterministic, seed-driven parser/state-machine exercisers in `src/fuzz_tests.zig`. They run with assertions and a counting allocator that fails on unbalanced allocations.

```sh
# Build/run the fuzz binary
zig build fuzz -Doptimize=ReleaseSafe -- smoke
zig build fuzz -Doptimize=ReleaseSafe -- http 123 --events-max=50000

# Makefile shortcuts
make fuzz                                  # smoke (ReleaseSafe)
make fuzz-one FUZZ=http SEED=123 EVENTS=1000000
make fuzz-canary                           # expected to FAIL (verifies failures propagate)
```

Targets: `http`, `ws_sse`, `migration`, `config`, `pool` (covers both `StaticSlotPool` and `PeerPool`), `alarm`, `egg_table`, `zygote`, `worker_pool`, `s3` (covers S3 parsers, SigV4, lease checks, and `s3_worker.RingQueue`), `wal`, plus `smoke` (runs every target with each target's fast CI event cap and seed 123) and `canary` (always errors, used to prove failure propagation). Usage: `fuzz <target|smoke> [seed] [--events-max=N]`. Seeds accept decimal or a 40-hex-character value.

**Success check:** each run prints `fuzz done target=<name> seed=<n>`; `smoke` prints `fuzz smoke ok`.

## 4. Measure Coverage

```sh
make cov
# coverage: open kcov-output/index.html
```

`make cov` builds `zig-out/bin/eggs-test` in `ReleaseSafe`, runs kcov on the unit-test binary, builds `zig-out/bin/fuzz`, runs smoke + five seeds × 50,000 events for all 11 fuzz targets, plus a hex-seed HTTP run and error-path cases (`no args`/`bogus`/`canary`), and writes an HTML report to `kcov-output/index.html`.

**Success check:** `kcov-output/index.html` exists and `src/` line coverage is reported.

## 5. Verify All Examples

```sh
zig build -Doptimize=ReleaseFast
sh examples/verify.sh
```

The verification script starts local daemons with a mock S3/webhook server and checks all 25 examples (`http`, SQLite, KV, queues, static assets, R2, router, RPC, alarms, cron, workflow, WebSocket echo/client, SSE, collab-doc, webhooks, JWT auth, rate limiting, schema API, vector search, AI agent, and more).

**Success check:** the script reports `OK` for every example and exits `0`.

## 6. Run Benchmarks

Run the 10 native Zig micro-benchmarks (`src/bench_native.zig`) to print ops/s, p50/p99/p99.9 latency, and allocation counts for zero-allocation subsystems (HTTP parser/forward/rewrite, `StaticSlotPool`, `PeerPool`, `s3_worker.RingQueue`, alarms, Egg table, UI formatting, and CLI config parsing):

```sh
zig build bench -Doptimize=ReleaseFast
# or: make bench
```

**Success check:** the native benchmark table prints without assertions failing.

## 7. GitHub Actions CI/CD

Workflows live in `.github/workflows/` and mirror the Fairyfly layout adapted for `eggs`:

- **`ci.yml`** runs on pushes, pull requests, and manual dispatch:
  - `tidy`: `zig fmt --check build.zig src/`
  - `ff-runtime`: tries the official GitHub `ff` `install.sh` first; if its release is older than the required `ff` 0.6.0 (currently the latest published release is 0.5.0), it builds `ff` 0.6.0 from a pinned `AbdElMajidOuhamane/ff` GitHub commit for Linux/macOS and shares the binaries with test jobs
  - `build-test` matrix: Linux musl static (`ReleaseFast` io_uring and epoll, `ReleaseSafe`, `Debug`) and macOS native (`ReleaseFast`); each row runs build, unit tests, and the integration suites, with all 25 examples verified on Linux
  - `fuzz-smoke`: fuzz smoke in `ReleaseSafe` and `ReleaseFast`, plus a canary run that must fail to prove errors propagate
  - `valgrind`: advisory memcheck of the fuzzer smoke suite
  - `coverage`: kcov coverage of unit tests and all fuzz targets on Ubuntu 22.04, uploaded as `kcov-report`
- **`fuzz.yml`**: nightly deterministic fuzzing for every target (commit SHA as seed) plus manual dispatch
- **`release.yaml`**: runs on `v*` tags or manual dispatch with `tag`:
  - Validates that the tag matches `.version` in `build.zig.zon` (for example `v0.1.0`; suffix tags like `v0.1.0-rc1` are allowed)
  - Builds raw binaries and `.tar.gz` archives with the latest matching Fairyfly (`ff >= 0.6.0`) binary fetched via `scripts/fetch-ff.sh` (falling back to building from the pinned `ff` commit until `ff v0.6.0` is published) and embedded with `-Dembed-ff=...` (plus `README.md`, `LICENSE`, and `seccomp-iouring.json` on Linux `io_uring` archives) for `linux-x86_64`, `linux-aarch64`, `linux-x86_64-epoll`, `linux-aarch64-epoll`, `macos-aarch64`, and `macos-x86_64`
  - Verifies static musl linking/expected architecture and absence of DWARF sections, runs `eggs --version` on native-runnable builds, and publishes a GitHub Release with `sha256sums.txt`
  - Optional Slack failure alert when the `SLACK_RELEASE_WEBHOOK` secret is configured
- **`release_validate.yml`**: checks the latest release's assets and Linux binary checksum every 6 hours, after each release, and manually (skips gracefully if no release exists yet)
- **`dependabot.yml`**: weekly grouped updates for SHA-pinned GitHub Actions

To cut a release, bump `.version` in `build.zig.zon`, commit and push to the default branch, then push a matching tag with `git tag v0.1.0 && git push origin v0.1.0` (or run the **Release** workflow manually with the tag input).

## Related

- [Getting Started](../tutorials/getting-started.md) — run the daemon and examples.
- [Troubleshooting](troubleshoot.md) — diagnose startup/hatch/auth/S3/alarm failures.
- [Limits and Defaults](../reference/limits-and-defaults.md) — timeout and buffer constants exercised by the tests.
- [Architecture](../../ARCHITECTURE.md) — internal design and directory layout.
