#!/usr/bin/env python3
"""Reproducible benchmark: eggs (Zig + ff/QuickJS-ng) vs Cloudflare workerd (SQLite DO).

Each phase (idle, cold-start, 1-actor, N-actor) runs in its own fresh daemon
instance so leftover actors never contaminate RSS measurements.
You can also run `--only eggs --json-out eggs.json` and
`--only workerd --json-out workerd.json` solo, then `--compare eggs.json workerd.json`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import http.client
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = Path(__file__).resolve().parent


def which_or(path: str | None, fallbacks: list[str]) -> str | None:
    if path:
        return path if os.path.exists(path) else shutil.which(path)
    for cand in fallbacks:
        if os.path.isabs(cand) or "/" in cand:
            if os.path.exists(cand) and os.access(cand, os.X_OK):
                return cand
        else:
            found = shutil.which(cand)
            if found:
                return found
    return None


def file_size_mb(path: str | None) -> float:
    if not path or not os.path.exists(path):
        return 0.0
    return os.path.getsize(path) / (1024 * 1024)


def process_tree_rss_mb(root_pid: int) -> float:
    """Sum RSS (in MiB) of `root_pid` and all descendant processes."""
    try:
        out = subprocess.check_output(
            ["ps", "-eo", "pid=,ppid=,rss="],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return 0.0

    children: dict[int, list[int]] = {}
    rss_kb: dict[int, int] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) != 3:
            continue
        try:
            pid, ppid, rss = int(parts[0]), int(parts[1]), int(parts[2])
        except ValueError:
            continue
        children.setdefault(ppid, []).append(pid)
        rss_kb[pid] = rss

    total_kb = 0
    stack = [root_pid]
    seen: set[int] = set()
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        total_kb += rss_kb.get(cur, 0)
        stack.extend(children.get(cur, ()))
    return total_kb / 1024.0


def percentile(sorted_vals: list[float], p: float) -> float:
    if not sorted_vals:
        return 0.0
    idx = (len(sorted_vals) - 1) * p
    lo = int(idx)
    hi = min(lo + 1, len(sorted_vals) - 1)
    frac = idx - lo
    return sorted_vals[lo] * (1.0 - frac) + sorted_vals[hi] * frac


def wait_ready(host: str, port: int, timeout_s: float = 15.0) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        conn = http.client.HTTPConnection(host, port, timeout=1.0)
        try:
            conn.request("GET", "/_eggs/health")
            resp = conn.getresponse()
            resp.read()
            if resp.status == 200:
                return
        except Exception:
            pass
        finally:
            conn.close()
        time.sleep(0.05)
    raise RuntimeError(f"server on {host}:{port} did not become ready within {timeout_s}s")


def request_once(host: str, port: int, method: str, path: str) -> tuple[int, bytes, float]:
    t0 = time.perf_counter()
    conn = http.client.HTTPConnection(host, port, timeout=10.0)
    try:
        conn.request(method, path)
        resp = conn.getresponse()
        body = resp.read()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        return resp.status, body, dt_ms
    finally:
        conn.close()


def run_keepalive_load(
    host: str,
    port: int,
    paths: list[str],
    duration_s: float,
    concurrency: int,
    keep_alive: bool = True,
) -> dict:
    stop_at = time.monotonic() + duration_s

    def worker(worker_id: int) -> tuple[list[float], int]:
        latencies: list[float] = []
        errors = 0
        conn = http.client.HTTPConnection(host, port, timeout=5.0)
        idx = worker_id
        headers = {} if keep_alive else {"Connection": "close"}
        try:
            while time.monotonic() < stop_at:
                path = paths[idx % len(paths)]
                idx += 1
                t0 = time.perf_counter()
                try:
                    conn.request("POST", path, headers=headers)
                    resp = conn.getresponse()
                    resp.read()
                    if resp.status != 200:
                        errors += 1
                    else:
                        latencies.append((time.perf_counter() - t0) * 1000.0)
                    if not keep_alive:
                        conn.close()
                except Exception:
                    errors += 1
                    conn.close()
                    conn = http.client.HTTPConnection(host, port, timeout=5.0)
        finally:
            conn.close()
        return latencies, errors

    t_start = time.monotonic()
    all_lat: list[float] = []
    total_err = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as pool:
        futs = [pool.submit(worker, i) for i in range(concurrency)]
        for f in futs:
            lats, errs = f.result()
            all_lat.extend(lats)
            total_err += errs
    elapsed = max(0.001, time.monotonic() - t_start)

    all_lat.sort()
    ok = len(all_lat)
    return {
        "rps": ok / elapsed,
        "ok": ok,
        "errors": total_err,
        "p50_ms": percentile(all_lat, 0.50),
        "p95_ms": percentile(all_lat, 0.95),
        "p99_ms": percentile(all_lat, 0.99),
        "max_ms": all_lat[-1] if all_lat else 0.0,
    }


def stop_proc(proc: subprocess.Popen | None) -> None:
    if proc is None or proc.poll() is not None:
        return
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3)


@contextlib.contextmanager
def spawn_phase(
    name: str,
    make_cmd: Callable[[Path], tuple[list[str], Path]],
    host: str,
    port: int,
):
    """Run a single isolated benchmark phase in a fresh temp dir and daemon."""
    with tempfile.TemporaryDirectory(prefix=f"bench-{name}-") as tmp:
        tmp_dir = Path(tmp)
        cmd, cwd = make_cmd(tmp_dir)
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        try:
            wait_ready(host, port, timeout_s=15.0)
            yield proc
        except Exception:
            stop_proc(proc)
            if proc.stdout:
                out = proc.stdout.read()
                if out:
                    sys.stderr.write(f"--- {name} output ---\n{out}\n")
            raise
        finally:
            stop_proc(proc)


def bench_target(
    name: str,
    make_cmd: Callable[[Path], tuple[list[str], Path]],
    host: str,
    port: int,
    binary_mb: float,
    args: argparse.Namespace,
    keep_alive: bool = True,
) -> dict:
    # Phase 1: Idle RSS (0 actors)
    with spawn_phase(name, make_cmd, host, port) as proc:
        time.sleep(0.15)
        idle_rss = process_tree_rss_mb(proc.pid)

    # Phase 2: Cold start (hatch) latency across N fresh actors (1 warmup hatch first)
    cold_lats: list[float] = []
    with spawn_phase(name, make_cmd, host, port):
        st, _, _ = request_once(host, port, "POST", "/eggs/cold-warmup/inc")
        if st != 200:
            raise RuntimeError(f"{name} cold-warmup failed: HTTP {st}")
        for i in range(args.cold_n):
            status, body, dt_ms = request_once(host, port, "POST", f"/eggs/cold-{i}/inc")
            if status != 200:
                raise RuntimeError(f"{name} cold-{i} failed: HTTP {status} {body!r}")
            payload = json.loads(body)
            if payload.get("count") != 1:
                raise RuntimeError(f"{name} cold-{i} unexpected count: {payload}")
            cold_lats.append(dt_ms)
    cold_lats.sort()

    # Phase 3: Warm single-actor throughput & true 1-actor RSS
    with spawn_phase(name, make_cmd, host, port) as proc:
        st, _, _ = request_once(host, port, "POST", "/eggs/hot/inc")
        if st != 200:
            raise RuntimeError(f"{name} warm-up failed: HTTP {st}")
        single = run_keepalive_load(
            host, port, ["/eggs/hot/inc"], args.duration, args.concurrency, keep_alive=keep_alive,
        )
        single_rss = process_tree_rss_mb(proc.pid)

    # Phase 4: Warm N-actor fan-out & true N-actor RSS
    actor_paths = [f"/eggs/actor-{i}/inc" for i in range(args.actors)]
    with spawn_phase(name, make_cmd, host, port) as proc:
        for p in actor_paths:
            st, _, _ = request_once(host, port, "POST", p)
            if st != 200:
                raise RuntimeError(f"{name} actor prewarm {p} failed: HTTP {st}")
        multi = run_keepalive_load(
            host, port, actor_paths, args.duration, args.concurrency, keep_alive=keep_alive,
        )
        multi_rss = process_tree_rss_mb(proc.pid)

    return {
        "target": name,
        "binary_mb": binary_mb,
        "idle_rss_mb": idle_rss,
        "cold_p50_ms": percentile(cold_lats, 0.50),
        "cold_p95_ms": percentile(cold_lats, 0.95),
        "cold_p99_ms": percentile(cold_lats, 0.99),
        "cold_max_ms": cold_lats[-1] if cold_lats else 0.0,
        "single": single,
        "single_rss_mb": single_rss,
        "multi": multi,
        "multi_rss_mb": multi_rss,
        "meta": {
            "duration": args.duration,
            "concurrency": args.concurrency,
            "cold_n": args.cold_n,
            "actors": args.actors,
        },
    }


def run_eggs(args: argparse.Namespace) -> dict:
    eggs_bin = which_or(args.eggs_bin, [str(ROOT / "zig-out/bin/eggs"), "eggs"])
    ff_bin = which_or(args.ff_bin, ["ff", "/usr/local/bin/ff"])
    if not eggs_bin:
        raise RuntimeError("eggs binary not found (build with: zig build -Doptimize=ReleaseFast)")
    if not ff_bin:
        raise RuntimeError("ff binary not found in PATH")

    bin_mb = file_size_mb(eggs_bin) + file_size_mb(ff_bin)

    def make_cmd(tmp_dir: Path) -> tuple[list[str], Path]:
        cmd = [
            eggs_bin,
            "--host", "127.0.0.1",
            "--port", "18798",
            "--base-port", "29400",
            "--data-dir", str(tmp_dir),
            "--entry", str(ROOT / "examples/counter.js"),
            "--boot-js", str(ROOT / "runtime/egg_boot.js"),
            "--ff-bin", ff_bin,
            "--idle-ms", "60000",
            "--log-format", "json",
        ]
        if args.no_sandbox:
            cmd.append("--no-sandbox")
        return cmd, ROOT

    return bench_target("eggs", make_cmd, "127.0.0.1", 18798, bin_mb, args, keep_alive=False)


def run_workerd(args: argparse.Namespace) -> dict:
    workerd_bin = which_or(
        args.workerd_bin,
        [str(BENCH_DIR / "node_modules/.bin/workerd"), "workerd"],
    )
    if not workerd_bin:
        raise RuntimeError("workerd binary not found (install with: npm --prefix bench/vs-workerd install workerd)")

    real_bin_mb = file_size_mb(workerd_bin)
    if real_bin_mb < 1.0:
        for cand in (BENCH_DIR / "node_modules/@cloudflare").glob("workerd-*/bin/workerd"):
            real_bin_mb = file_size_mb(str(cand))
            break

    def make_cmd(tmp_dir: Path) -> tuple[list[str], Path]:
        shutil.copy(BENCH_DIR / "workerd/counter.js", tmp_dir / "counter.js")
        shutil.copy(BENCH_DIR / "workerd/config.capnp", tmp_dir / "config.capnp")
        return [workerd_bin, "serve", str(tmp_dir / "config.capnp")], tmp_dir

    return bench_target("workerd", make_cmd, "127.0.0.1", 18799, real_bin_mb, args, keep_alive=True)


def print_table(results: list[dict], args: argparse.Namespace) -> None:
    meta = results[0].get("meta", {}) if results else {}
    duration = meta.get("duration", args.duration)
    concurrency = meta.get("concurrency", args.concurrency)
    cold_n = meta.get("cold_n", args.cold_n)
    actors = meta.get("actors", args.actors)

    print()
    print(f"Benchmark (solo phases): duration={duration}s concurrency={concurrency} cold_n={cold_n} actors={actors}")
    print()
    headers = ["Metric"] + [r["target"] for r in results]
    rows = [
        ["Binary size (MB)"] + [f"{r['binary_mb']:.2f}" for r in results],
        ["Idle RSS (MiB)"] + [f"{r['idle_rss_mb']:.1f}" for r in results],
        ["Cold start p50 / p95 / p99 / p100 (ms)"] + [
            f"{r['cold_p50_ms']:.2f} / {r['cold_p95_ms']:.2f} / {r['cold_p99_ms']:.2f} / {r.get('cold_max_ms', r['cold_p99_ms']):.2f}"
            for r in results
        ],
        ["1-actor req/s"] + [f"{r['single']['rps']:.0f}" for r in results],
        ["1-actor p50 / p95 / p99 / p100 (ms)"] + [
            f"{r['single']['p50_ms']:.2f} / {r['single']['p95_ms']:.2f} / {r['single']['p99_ms']:.2f} / {r['single'].get('max_ms', r['single']['p99_ms']):.2f}"
            for r in results
        ],
        ["1-actor errors"] + [f"{r['single']['errors']}" for r in results],
        ["1-actor RSS (MiB)"] + [f"{r['single_rss_mb']:.1f}" for r in results],
        [f"{actors}-actor req/s"] + [f"{r['multi']['rps']:.0f}" for r in results],
        [f"{actors}-actor p50 / p95 / p99 / p100 (ms)"] + [
            f"{r['multi']['p50_ms']:.2f} / {r['multi']['p95_ms']:.2f} / {r['multi']['p99_ms']:.2f} / {r['multi'].get('max_ms', r['multi']['p99_ms']):.2f}"
            for r in results
        ],
        [f"{actors}-actor errors"] + [f"{r['multi']['errors']}" for r in results],
        [f"{actors}-actor RSS (MiB)"] + [f"{r['multi_rss_mb']:.1f}" for r in results],
    ]

    widths = [max(len(str(row[i])) for row in [headers] + rows) for i in range(len(headers))]
    fmt = "| " + " | ".join(f"{{:<{w}}}" for w in widths) + " |"
    print(fmt.format(*headers))
    print("| " + " | ".join("-" * w for w in widths) + " |")
    for row in rows:
        print(fmt.format(*row))
    print()


def main() -> int:
    ap = argparse.ArgumentParser(description="Benchmark eggs vs workerd (SQLite Durable Objects)")
    ap.add_argument("--only", choices=["both", "eggs", "workerd"], default="both")
    ap.add_argument("--compare", nargs="+", metavar="JSON", help="Compare solo JSON result files")
    ap.add_argument("--eggs-bin", default=None)
    ap.add_argument("--ff-bin", default=None)
    ap.add_argument("--workerd-bin", default=None)
    ap.add_argument("--duration", type=float, default=5.0)
    ap.add_argument("--concurrency", type=int, default=16)
    ap.add_argument("--cold-n", type=int, default=20)
    ap.add_argument("--actors", type=int, default=16)
    ap.add_argument("--no-sandbox", action="store_true", help="Pass --no-sandbox to eggs")
    ap.add_argument("--json-out", default=None)
    args = ap.parse_args()

    if args.compare:
        results: list[dict] = []
        for path in args.compare:
            data = json.loads(Path(path).read_text())
            if isinstance(data, list):
                results.extend(data)
            else:
                results.append(data)
        print_table(results, args)
        return 0

    results = []
    if args.only in ("both", "eggs"):
        results.append(run_eggs(args))
    if args.only in ("both", "workerd"):
        results.append(run_workerd(args))

    print_table(results, args)
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(results, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
