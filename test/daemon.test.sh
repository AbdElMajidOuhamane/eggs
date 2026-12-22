#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-it.XXXXXX")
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
    --port 18791 \
    --base-port 29200 \
    --data-dir "$TMP_DIR/data" \
    --entry examples/counter.js \
    --idle-ms 5000 \
    --admin-token test_tok_123 \
    > "$TMP_DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18791/_eggs/health >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 0.1
done

curl -sf http://127.0.0.1:18791/_eggs/health | grep -q '"ok":true'

UNAUTH_CODE=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:18791/_eggs/stats)
[ "$UNAUTH_CODE" = "401" ]

curl -sf -H "Authorization: Bearer test_tok_123" http://127.0.0.1:18791/_eggs/stats | grep -q '"active_eggs"'
curl -sf -H "Authorization: Bearer test_tok_123" http://127.0.0.1:18791/_eggs/metrics | grep -q 'eggs_requests_total'

OUT1=$(curl -sf -X POST http://127.0.0.1:18791/eggs/alpha/inc)
echo "$OUT1" | grep -q '"count":1'

OUT2=$(curl -sf -X POST http://127.0.0.1:18791/eggs/alpha/inc)
echo "$OUT2" | grep -q '"count":2'

curl -sf -H "Authorization: Bearer test_tok_123" http://127.0.0.1:18791/_eggs/list | grep -q '"alpha"'

curl -sf -X POST -H "Authorization: Bearer test_tok_123" http://127.0.0.1:18791/_eggs/hibernate/alpha >/dev/null
sleep 0.3

WAKE_OUT=$(curl -sf http://127.0.0.1:18791/eggs/alpha/)
echo "$WAKE_OUT" | grep -q '"count":2'

curl -sf -X POST -H "Authorization: Bearer test_tok_123" "http://127.0.0.1:18791/_eggs/alarm/alpha?in_ms=5000" >/dev/null
curl -sf -X DELETE -H "Authorization: Bearer test_tok_123" "http://127.0.0.1:18791/_eggs/alarm/alpha" >/dev/null

echo "daemon integration ok"
