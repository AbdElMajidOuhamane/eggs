#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."

if [ ! -x ./zig-out/bin/eggs ]; then
    echo "Building eggs (ReleaseFast)..."
    zig build -Doptimize=ReleaseFast
fi

if [ "$#" -gt 0 ]; then
    exec python3 bench/vs-workerd/bench.py "$@"
fi

if command -v workerd >/dev/null 2>&1 || [ -x ./bench/vs-workerd/node_modules/.bin/workerd ]; then
    exec python3 bench/vs-workerd/bench.py --only both
else
    echo "workerd not found — running eggs only."
    echo "To compare against workerd: npm --prefix bench/vs-workerd install workerd"
    exec python3 bench/vs-workerd/bench.py --only eggs
fi
