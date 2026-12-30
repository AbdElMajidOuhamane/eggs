#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-mig.XXXXXX")
MOCK_PID=""
N1_PID=""
N2_PID=""
N3_PID=""

cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ]; then
        for f in "$TMP_DIR/s3.log" "$TMP_DIR/n1.log" "$TMP_DIR/n2.log" "$TMP_DIR/n3.log"; do
            if [ -f "$f" ]; then
                echo "=== $(basename "$f") ===" >&2
                cat "$f" >&2
            fi
        done
    fi
    for p in "$N1_PID" "$N2_PID" "$N3_PID" "$MOCK_PID"; do
        if [ -n "$p" ]; then
            kill -9 "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT HUP INT TERM

cat > "$TMP_DIR/mig_app.js" <<'EOF'
export default {
  websocket(ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS c (id INTEGER PRIMARY KEY, n INTEGER, alarms INTEGER)");
    ctx.db.execNoArgs("INSERT OR IGNORE INTO c (id, n, alarms) VALUES (1, 0, 0)");
    return {
      message(ws, data) {
        const row = ctx.db.row("SELECT n FROM c WHERE id = 1");
        ws.send(`count=${row.n}:${data}`);
      },
    };
  },
  async onAlarm(ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS c (id INTEGER PRIMARY KEY, n, alarms)");
    ctx.db.execNoArgs("INSERT OR IGNORE INTO c (id, n, alarms) VALUES (1, 0, 0)");
    ctx.db.execNoArgs("UPDATE c SET alarms = alarms + 1 WHERE id = 1");
  },
  async fetch(req, ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS c (id INTEGER PRIMARY KEY, n INTEGER, alarms INTEGER)");
    ctx.db.execNoArgs("INSERT OR IGNORE INTO c (id, n, alarms) VALUES (1, 0, 0)");
    const path = req.url.split("?")[0];
    if (req.method === "POST" && path === "/inc") {
      ctx.db.execNoArgs("UPDATE c SET n = n + 1 WHERE id = 1");
    }
    const row = ctx.db.row("SELECT n, alarms FROM c WHERE id = 1");
    return Response.json({ id: ctx.id, count: row.n, alarms: row.alarms });
  },
};
EOF

PYTHON_BIN="python3"
if [ -x /Library/Frameworks/Python.framework/Versions/3.13/bin/python3 ]; then
    PYTHON_BIN="/Library/Frameworks/Python.framework/Versions/3.13/bin/python3"
fi

"$PYTHON_BIN" - <<'PY' > "$TMP_DIR/s3.log" 2>&1 &
import http.server, hashlib, threading, urllib.parse

LOCK = threading.Lock()
OBJECTS = {}

class MockS3(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        parts = urllib.parse.urlsplit(self.path)
        qs = urllib.parse.parse_qs(parts.query)
        if qs.get("list-type") == ["2"]:
            bucket_prefix = parts.path.rstrip("/") + "/"
            raw_prefix = qs.get("prefix", [""])[0]
            with LOCK:
                keys = []
                for p in OBJECTS.keys():
                    if p.startswith(bucket_prefix):
                        rel = p[len(bucket_prefix):]
                        if rel.startswith(raw_prefix):
                            keys.append(rel)
            items = "".join(f"<Contents><Key>{k}</Key></Contents>" for k in keys)
            xml = f"<ListBucketResult>{items}</ListBucketResult>".encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/xml")
            self.send_header("Content-Length", str(len(xml)))
            self.end_headers()
            self.wfile.write(xml)
            return
        with LOCK:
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
        with LOCK:
            existing = OBJECTS.get(self.path)
            if if_none_match == "*" and existing is not None:
                self.send_response(412)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if if_match is not None and (existing is None or existing[1] != if_match):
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
    def do_DELETE(self):
        with LOCK:
            OBJECTS.pop(self.path, None)
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

http.server.ThreadingHTTPServer(("127.0.0.1", 19181), MockS3).serve_forever()
PY
MOCK_PID=$!
i=0
while [ "$i" -lt 50 ]; do
    if curl -s -o /dev/null http://127.0.0.1:19181/_ready 2>/dev/null; then break; fi
    i=$((i + 1)); sleep 0.1
done
curl -s -o /dev/null http://127.0.0.1:19181/_ready || { echo "mock s3 failed to start" >&2; exit 1; }

# Node 1 (us-east, with region peer routing to eu-west)
"$EGGS" --host 127.0.0.1 --port 18797 --base-port 30400 --data-dir "$TMP_DIR/n1" \
    --entry "$TMP_DIR/mig_app.js" --idle-ms 60000 --node-id node-us --region us-east \
    --region-peer eu-west=127.0.0.1:18798 \
    --advertise-addr 127.0.0.1:18797 --s3-endpoint http://127.0.0.1:19181 \
    --s3-bucket eggs-mig --admin-token mig_tok > "$TMP_DIR/n1.log" 2>&1 &
N1_PID=$!

# Node 2 (eu-west)
"$EGGS" --host 127.0.0.1 --port 18798 --base-port 30600 --data-dir "$TMP_DIR/n2" \
    --entry "$TMP_DIR/mig_app.js" --idle-ms 60000 --node-id node-eu --region eu-west \
    --advertise-addr 127.0.0.1:18798 --s3-endpoint http://127.0.0.1:19181 \
    --s3-bucket eggs-mig --admin-token mig_tok > "$TMP_DIR/n2.log" 2>&1 &
N2_PID=$!

for p in 18797 18798; do
    i=0
    while [ "$i" -lt 100 ]; do
        if curl -sf "http://127.0.0.1:$p/_eggs/health" >/dev/null 2>&1; then break; fi
        i=$((i + 1)); sleep 0.1
    done
    curl -sf "http://127.0.0.1:$p/_eggs/health" >/dev/null 2>&1 || { echo "node on $p failed to start" >&2; exit 1; }
done

# 1. Hatch on Node 1 & verify region in lease.json
curl -sf -X POST http://127.0.0.1:18797/eggs/m1/inc | grep -q '"count":1'
curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/lease.json | grep -q '"region":"us-east"'

# 1b. Cold hatch with X-Egg-Region: eu-west sent to Node 1 forwards to Node 2
curl -sf -X POST -H "X-Egg-Region: eu-west" http://127.0.0.1:18797/eggs/m_eu/inc | grep -q '"count":1'
curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m_eu/lease.json | grep -q '"region":"eu-west"'

# 2. Forward HTTP + WebSocket through Node 2 to lease owner Node 1
curl -sf -X POST http://127.0.0.1:18798/eggs/m1/inc | grep -q '"count":2'

"$PYTHON_BIN" - <<'PY'
import base64, os, socket, struct
sock = socket.create_connection(("127.0.0.1", 18798), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
sock.sendall((
    f"GET /eggs/m1/ws HTTP/1.1\r\nHost: 127.0.0.1:18798\r\n"
    f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
).encode())
resp = b""
while b"\r\n\r\n" not in resp:
    resp += sock.recv(4096)
assert b"101 Switching Protocols" in resp, resp
mask = os.urandom(4)
payload = b"hi"
sock.sendall(struct.pack("!BB", 0x81, 0x80 | len(payload)) + mask + bytes(b ^ mask[i & 3] for i, b in enumerate(payload)))
b0, b1 = sock.recv(2)
ln = b1 & 0x7f
data = sock.recv(ln)
assert data == b"count=2:hi", data
sock.close()
PY

# 3. Live migrate m1 from Node 1 -> Node 2
curl -sf -X POST -H "Authorization: Bearer mig_tok" "http://127.0.0.1:18797/_eggs/migrate/m1?region=eu-west" | grep -q '"migrated":true'
curl -sf http://127.0.0.1:18798/eggs/m1/ | grep -q '"count":2'
curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/lease.json | grep -q '"region":"eu-west"'

# 4. Schedule alarm on Node 2, wait for async alarm.json upload, kill Node 2 with SIGKILL, verify alarm fires on Node 3
curl -sf -X POST -H "Authorization: Bearer mig_tok" "http://127.0.0.1:18798/_eggs/alarm/m1?in_ms=500" >/dev/null
i=0
while [ "$i" -lt 50 ]; do
    if curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/alarm.json >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
done
curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/alarm.json >/dev/null 2>&1 || { echo "alarm.json not uploaded before SIGKILL" >&2; exit 1; }
kill -9 "$N2_PID"; wait "$N2_PID" 2>/dev/null || true; N2_PID=""

# Expire/clear lease in mock S3 to simulate TTL expiry after host crash, then start Node 3
curl -sf -X DELETE http://127.0.0.1:19181/eggs-mig/eggs/default/m1/lease.json >/dev/null
"$EGGS" --host 127.0.0.1 --port 18799 --base-port 30800 --data-dir "$TMP_DIR/n3" \
    --entry "$TMP_DIR/mig_app.js" --idle-ms 60000 --node-id node-us2 --region us-west \
    --alarm-scan-ms 300 \
    --advertise-addr 127.0.0.1:18799 --s3-endpoint http://127.0.0.1:19181 \
    --s3-bucket eggs-mig --admin-token mig_tok > "$TMP_DIR/n3.log" 2>&1 &
N3_PID=$!

i=0
while [ "$i" -lt 100 ]; do
    if curl -sf http://127.0.0.1:18799/_eggs/health >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
done
curl -sf http://127.0.0.1:18799/_eggs/health >/dev/null 2>&1 || { echo "node 3 failed to start" >&2; exit 1; }

# Do NOT send an HTTP request to /eggs/m1/ first: wait until Node 3 autonomously discovers and deletes alarm.json.
i=0
while [ "$i" -lt 60 ]; do
    if ! curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/alarm.json >/dev/null 2>&1; then break; fi
    i=$((i + 1)); sleep 0.1
done
! curl -sf http://127.0.0.1:19181/eggs-mig/eggs/default/m1/alarm.json >/dev/null 2>&1 || { echo "node 3 did not fire remote alarm autonomously" >&2; exit 1; }
curl -sf http://127.0.0.1:18799/eggs/m1/ | grep -q '"count":2'
i=0
while [ "$i" -lt 20 ]; do
    if curl -sf http://127.0.0.1:18799/eggs/m1/ | grep -q '"alarms":1'; then break; fi
    i=$((i + 1)); sleep 0.1
done
curl -sf http://127.0.0.1:18799/eggs/m1/ | grep -q '"alarms":1'

# 5. Regression: stale local alarm.txt on Node 1 must not double-fire when m1 migrates back.
printf '1\n' > "$TMP_DIR/n1/eggs/m1/alarm.txt"
curl -sf -X POST -H "Authorization: Bearer mig_tok" "http://127.0.0.1:18799/_eggs/migrate/m1?region=us-east" | grep -q '"migrated":true'
curl -sf http://127.0.0.1:18797/eggs/m1/ | grep -q '"count":2'
sleep 1.0
curl -sf http://127.0.0.1:18797/eggs/m1/ | grep -q '"alarms":1'
[ ! -f "$TMP_DIR/n1/eggs/m1/alarm.txt" ]

echo "migration integration ok"
