#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-s3-wal.XXXXXX")
MOCK_PID=""
NODE1_PID=""
NODE2_PID=""

cleanup() {
    for p in "$NODE1_PID" "$NODE2_PID" "$MOCK_PID"; do
        if [ -n "$p" ]; then
            kill "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT HUP INT TERM

PYTHON_BIN="python3"
if [ -x /Library/Frameworks/Python.framework/Versions/3.13/bin/python3 ]; then
    PYTHON_BIN="/Library/Frameworks/Python.framework/Versions/3.13/bin/python3"
fi

"$PYTHON_BIN" - <<'PY' "$TMP_DIR/s3_store.json" > "$TMP_DIR/s3.log" 2>&1 &
import http.server, json, os, sys, hashlib, threading

STORE_LOCK = threading.Lock()
OBJECTS = {}  # path -> (bytes, etag)
FORCE_CONFLICT = {"lease_412": False}

class MockS3(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        if self.path == "/__mock/conflict_on":
            FORCE_CONFLICT["lease_412"] = True
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok")
            return
        self.send_response(404)
        self.end_headers()

    def do_GET(self):
        with STORE_LOCK:
            item = OBJECTS.get(self.path)
        if not item:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        data, etag = item
        self.send_response(200)
        self.send_header("ETag", etag)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_PUT(self):
        ln = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(ln)
        if_match = self.headers.get("If-Match")
        if_none_match = self.headers.get("If-None-Match")

        with STORE_LOCK:
            if FORCE_CONFLICT["lease_412"] and self.path.endswith("/lease.json"):
                self.send_response(412)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            existing = OBJECTS.get(self.path)
            if if_none_match == "*" and existing is not None:
                self.send_response(412)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if if_match is not None:
                if existing is None or existing[1] != if_match:
                    self.send_response(412)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
            etag = f'"{hashlib.md5(body + str(len(OBJECTS)).encode()).hexdigest()}"'
            OBJECTS[self.path] = (body, etag)

        self.send_response(200)
        self.send_header("ETag", etag)
        self.send_header("Content-Length", "0")
        self.end_headers()

http.server.ThreadingHTTPServer(("127.0.0.1", 19180), MockS3).serve_forever()
PY
MOCK_PID=$!
sleep 0.3

# Node 1 with S3 enabled & fast periodic backup
"$EGGS" \
    --host 127.0.0.1 \
    --port 18794 \
    --base-port 29800 \
    --data-dir "$TMP_DIR/node1" \
    --entry examples/counter.js \
    --idle-ms 60000 \
    --backup-ms 250 \
    --node-id node-1 \
    --advertise-addr 127.0.0.1:18794 \
    --s3-endpoint http://127.0.0.1:19180 \
    --s3-bucket eggs-test \
    --admin-token s3_tok_123 \
    > "$TMP_DIR/node1.log" 2>&1 &
NODE1_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18794/_eggs/health >/dev/null 2>&1; then break; fi
    i=$((i + 1))
    sleep 0.1
done

curl -sf -X POST http://127.0.0.1:18794/eggs/wal1/inc | grep -q '"count":1'
curl -sf -X POST http://127.0.0.1:18794/eggs/wal1/inc | grep -q '"count":2'
sleep 0.4
curl -sf -X POST http://127.0.0.1:18794/eggs/wal1/inc | grep -q '"count":3'
sleep 0.4

# Verify backup ran
curl -sf -H "Authorization: Bearer s3_tok_123" http://127.0.0.1:18794/_eggs/metrics | grep -E '^eggs_s3_backups_total [1-9]' >/dev/null
curl -sf http://127.0.0.1:19180/eggs-test/eggs/default/wal1/manifest.json | grep -q '"base_epoch":'

# Hibernate on node 1 -> pushes snapshot and resets manifest wal_seq to 0
curl -sf -X POST -H "Authorization: Bearer s3_tok_123" http://127.0.0.1:18794/_eggs/hibernate/wal1 >/dev/null
sleep 0.4
curl -sf http://127.0.0.1:19180/eggs-test/eggs/default/wal1/manifest.json | grep -q '"wal_seq":0'

# Re-hatch on node 1 (epoch 2) and ship new WAL deltas without wal/1.wal 412 collision
curl -sf -X POST http://127.0.0.1:18794/eggs/wal1/inc | grep -q '"count":4'
sleep 0.4
curl -sf -X POST http://127.0.0.1:18794/eggs/wal1/inc | grep -q '"count":5'
sleep 0.4
curl -sf -X POST -H "Authorization: Bearer s3_tok_123" http://127.0.0.1:18794/_eggs/hibernate/wal1 >/dev/null
sleep 0.4

# Node 2 with completely separate data-dir takes over cold from S3
"$EGGS" \
    --host 127.0.0.1 \
    --port 18795 \
    --base-port 30000 \
    --data-dir "$TMP_DIR/node2" \
    --entry examples/counter.js \
    --idle-ms 60000 \
    --node-id node-2 \
    --advertise-addr 127.0.0.1:18795 \
    --s3-endpoint http://127.0.0.1:19180 \
    --s3-bucket eggs-test \
    --admin-token s3_tok_123 \
    > "$TMP_DIR/node2.log" 2>&1 &
NODE2_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18795/_eggs/health >/dev/null 2>&1; then break; fi
    i=$((i + 1))
    sleep 0.1
done

curl -sf http://127.0.0.1:18795/eggs/wal1/ | grep -q '"count":5'

# Verify 412 lease-loss fencing
curl -sf -X POST http://127.0.0.1:19180/__mock/conflict_on >/dev/null
curl -sf -X POST http://127.0.0.1:18795/eggs/wal1/inc | grep -q '"count":6'
curl -sf -H "Authorization: Bearer s3_tok_123" http://127.0.0.1:18795/_eggs/metrics | grep -E '^eggs_s3_pulls_total [1-9]' >/dev/null

echo "s3_wal_lease integration ok"
