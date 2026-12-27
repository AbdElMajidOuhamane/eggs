#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-ws-hib.XXXXXX")
DAEMON_PID=""

cleanup() {
    if [ -n "$DAEMON_PID" ]; then
        kill "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT HUP INT TERM

cat > "$TMP_DIR/ws_echo.js" <<'EOF'
export default {
  fetch(req, ctx) {
    return new Response("ok");
  },
  websocket(ctx) {
    ctx.db.execNoArgs("CREATE TABLE IF NOT EXISTS c (id INTEGER PRIMARY KEY, n INTEGER)");
    ctx.db.execNoArgs("INSERT OR IGNORE INTO c (id, n) VALUES (1, 0)");
    return {
      message(ws, data) {
        ctx.db.execNoArgs("UPDATE c SET n = n + 1 WHERE id = 1");
        const row = ctx.db.row("SELECT n FROM c WHERE id = 1");
        const n = row.n;
        ws.send(`count=${n}:${data}`);
      },
    };
  },
};
EOF

"$EGGS" \
    --host 127.0.0.1 \
    --port 18792 \
    --base-port 29400 \
    --data-dir "$TMP_DIR/data" \
    --entry "$TMP_DIR/ws_echo.js" \
    --idle-ms 400 \
    --ws-hibernate-ms 400 \
    --admin-token ws_tok_123 \
    > "$TMP_DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18792/_eggs/health >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 0.1
done

PYTHON_BIN="python3"
if [ -x /Library/Frameworks/Python.framework/Versions/3.13/bin/python3 ]; then
    PYTHON_BIN="/Library/Frameworks/Python.framework/Versions/3.13/bin/python3"
fi

"$PYTHON_BIN" - <<'PY'
import base64, hashlib, os, socket, struct, time, urllib.request, json

def ws_send(sock, opcode, payload: bytes):
    mask = os.urandom(4)
    b0 = 0x80 | (opcode & 0x0f)
    n = len(payload)
    if n <= 125:
        hdr = struct.pack("!BB", b0, 0x80 | n)
    else:
        hdr = struct.pack("!BBH", b0, 0x80 | 126, n)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(hdr + mask + masked)

def ws_recv(sock):
    def read_exact(k):
        buf = b""
        while len(buf) < k:
            chunk = sock.recv(k - len(buf))
            if not chunk:
                raise RuntimeError("unexpected EOF")
            buf += chunk
        return buf
    b0, b1 = read_exact(2)
    op = b0 & 0x0f
    ln = b1 & 0x7f
    if ln == 126:
        (ln,) = struct.unpack("!H", read_exact(2))
    elif ln == 127:
        (ln,) = struct.unpack("!Q", read_exact(8))
    data = read_exact(ln)
    return op, data

def active_count():
    req = urllib.request.Request(
        "http://127.0.0.1:18792/_eggs/stats",
        headers={"Authorization": "Bearer ws_tok_123"},
    )
    with urllib.request.urlopen(req, timeout=3) as resp:
        return json.loads(resp.read().decode())["active_eggs"]

sock = socket.create_connection(("127.0.0.1", 18792), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
req = (
    f"GET /eggs/ws1/ws HTTP/1.1\r\n"
    f"Host: 127.0.0.1:18792\r\n"
    f"Upgrade: websocket\r\n"
    f"Connection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\n"
    f"Sec-WebSocket-Version: 13\r\n\r\n"
)
sock.sendall(req.encode())
resp = b""
while b"\r\n\r\n" not in resp:
    resp += sock.recv(4096)
assert b"101 Switching Protocols" in resp, resp

ws_send(sock, 0x1, b"hello")
op, data = ws_recv(sock)
assert op == 0x1 and data == b"count=1:hello", (op, data)
assert active_count() == 1

# Wait for WS hibernation + Egg hibernation.
deadline = time.time() + 5.0
while time.time() < deadline:
    if active_count() == 0:
        break
    time.sleep(0.1)
assert active_count() == 0, f"expected egg to hibernate, active={active_count()}"

# Ping while hibernated -> Pong without waking Egg.
ws_send(sock, 0x9, b"hb")
op, data = ws_recv(sock)
assert op == 0xA and data == b"hb", (op, data)
assert active_count() == 0, "ping should not wake egg"

# Send text message -> wakes Egg and preserves SQLite state.
ws_send(sock, 0x1, b"wake")
op, data = ws_recv(sock)
assert op == 0x1 and data == b"count=2:wake", (op, data)
assert active_count() == 1

ws_send(sock, 0x8, struct.pack("!H", 1000))
sock.close()
print("ws_hibernate ok")
PY
