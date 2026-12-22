# Benchmark: `eggs` vs. Cloudflare `workerd`

Reproducible benchmark comparing **`eggs`** (Zig + `libxev` + `ff` / QuickJS-ng OS-process actors) against **Cloudflare `workerd`** (SQLite-backed Durable Objects) on identical workloads.

## What It Measures

Both runtimes run the same SQLite-backed counter (`kv(key TEXT PRIMARY KEY, val INTEGER NOT NULL)`):
- **`eggs`**: [examples/counter.js](../../examples/counter.js)
- **`workerd`**: [workerd/counter.js](workerd/counter.js) + [workerd/config.capnp](workerd/config.capnp)

The harness ([bench.py](bench.py)) reports:
1. **Binary Size (MB)**: `eggs + ff` vs. `workerd`.
2. **Idle RSS (MiB)**: Daemon memory before any actor is hatched.
3. **Cold Start Latency (`p50` / `p95` / `p99` ms)**: First `POST /eggs/cold-<i>/inc` across fresh actors.
4. **1-Actor Throughput & Latency**: Serialized SQLite writes on a single hot actor (`req/s`, `p50`/`p95`/`p99`, RSS).
5. **Multi-Actor Fan-Out**: Concurrent writes across `N` active actors (`req/s`, `p50`/`p95`/`p99`, full process-tree RSS).

> **Note on RSS**: `bench.py` sums RSS across the entire process tree (`ps -eo pid=,ppid=,rss=`), so `eggs` includes all child `ff` processes.

## Quickstart (macOS / Linux)

1. Install `workerd` (optional — if omitted, `run.sh` benchmarks `eggs` alone):
   ```sh
   npm --prefix bench/vs-workerd install --no-save workerd
   ```
2. Run the benchmark:
   ```sh
   sh bench/vs-workerd/run.sh
   ```
   Or customize parameters:
   ```sh
   python3 bench/vs-workerd/bench.py --duration 10 --concurrency 32 --cold-n 20 --actors 16 --json-out results.json
   ```

## Running in Docker (Linux `io_uring` + `--simple-sandbox`)

Use the included default-deny seccomp profile ([seccomp-iouring.json](seccomp-iouring.json)) so `eggs` and `ff --simple-sandbox` run with `io_uring` enabled under seccomp (`Seccomp: 2`):

```sh
docker run --rm --security-opt seccomp=bench/vs-workerd/seccomp-iouring.json ...
```

## Architectural Trade-Off

- **`workerd`** runs V8 isolates inside a single process (fast isolate startup and JIT throughput, larger base binary/memory, shared-process blast radius).
- **`eggs`** runs each actor in an isolated `ff` OS process with Landlock + seccomp-bpf + QuickJS-ng (`<1 MB` daemon, tiny idle footprint, kernel-level process isolation).
