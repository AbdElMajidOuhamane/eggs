#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-zygote-lru.XXXXXX")
DAEMON_PID=""

cleanup() {
    if [ -n "$DAEMON_PID" ]; then
        kill "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT HUP INT TERM

"$EGGS" \
    --host 127.0.0.1 \
    --port 18793 \
    --base-port 29600 \
    --data-dir "$TMP_DIR/data" \
    --entry examples/counter.js \
    --idle-ms 60000 \
    --zygote-pool 2 \
    --max-active-eggs 2 \
    --admin-token z_tok_123 \
    > "$TMP_DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18793/_eggs/health >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 0.1
done

# Give the sweep timer a moment to warm up the standby zygote pool.
sleep 0.8

# Hatch egg1 and egg2 (both should claim standby zygotes).
curl -sf -X POST http://127.0.0.1:18793/eggs/e1/inc | grep -q '"count":1'
sleep 0.1
curl -sf -X POST http://127.0.0.1:18793/eggs/e2/inc | grep -q '"count":1'
sleep 0.1

# Touch e1 so e2 becomes the least-recently-used idle egg.
curl -sf -X POST http://127.0.0.1:18793/eggs/e1/inc | grep -q '"count":2'
sleep 0.1

# Hatch e3 -> triggers LRU eviction of e2.
curl -sf -X POST http://127.0.0.1:18793/eggs/e3/inc | grep -q '"count":1'
sleep 0.4

METRICS=$(curl -sf -H "Authorization: Bearer z_tok_123" http://127.0.0.1:18793/_eggs/metrics)
echo "$METRICS" | grep -E '^eggs_zygote_claims_total [1-9]' >/dev/null
echo "$METRICS" | grep -E '^eggs_evictions_total [1-9]' >/dev/null

# Verify e2 wakes cleanly with its persisted SQLite count=1.
curl -sf http://127.0.0.1:18793/eggs/e2/ | grep -q '"count":1'

echo "zygote_lru integration ok"
