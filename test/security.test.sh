#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-sec.XXXXXX")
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
    --port 18799 \
    --base-port 30600 \
    --data-dir "$TMP_DIR/data" \
    --entry examples/counter.js \
    --max-stored-eggs 2 \
    --idle-ms 5000 \
    > "$TMP_DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18799/_eggs/health >/dev/null 2>&1; then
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
import socket

HOST, PORT = "127.0.0.1", 18799

def raw_send(payload: bytes) -> bytes:
    s = socket.create_connection((HOST, PORT), timeout=3)
    s.settimeout(1.0)
    try:
        s.sendall(payload)
        chunks = []
        while True:
            try:
                d = s.recv(4096)
            except socket.timeout:
                break
            if not d:
                break
            chunks.append(d)
        return b"".join(chunks)
    finally:
        s.close()

# 1a. Early direct response with unread body (headers sent before body) must return Connection: close (blocks CL.0 smuggling).
smuggled = b"GET /_eggs/health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
s = socket.create_connection((HOST, PORT), timeout=3)
s.settimeout(1.0)
try:
    s.sendall(
        b"POST /apps/nonexistent/eggs/a/inc HTTP/1.1\r\n"
        b"Host: 127.0.0.1\r\n"
        b"Connection: keep-alive\r\n"
        + f"Content-Length: {len(smuggled)}\r\n\r\n".encode()
    )
    resp = b""
    while b"unknown app" not in resp:
        d = s.recv(4096)
        if not d:
            break
        resp += d
    assert resp.startswith(b"HTTP/1.1 404 "), f"expected 404, got: {resp!r}"
    assert b"Connection: close\r\n" in resp, f"expected Connection: close on unread body, got: {resp!r}"
    try:
        s.sendall(smuggled)
        extra = s.recv(4096)
    except OSError:
        extra = b""
    assert b"HTTP/1.1 " not in extra, f"smuggled second response detected: {extra!r}"
finally:
    s.close()

# 1b. Early direct response with full body in same packet must still never execute body as a second request.
req = (
    b"POST /apps/nonexistent/eggs/a/inc HTTP/1.1\r\n"
    b"Host: 127.0.0.1\r\n"
    b"Connection: keep-alive\r\n"
    + f"Content-Length: {len(smuggled)}\r\n\r\n".encode()
    + smuggled
)
resp = raw_send(req)
assert resp.startswith(b"HTTP/1.1 404 "), f"expected 404, got: {resp!r}"
assert resp.count(b"HTTP/1.1 ") == 1, f"smuggled second response detected: {resp!r}"

# 2. Pre-parse error on a reused keep-alive connection must return Connection: close.
s = socket.create_connection((HOST, PORT), timeout=3)
s.settimeout(1.0)
try:
    s.sendall(b"GET /_eggs/health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n")
    r1 = s.recv(4096)
    assert r1.startswith(b"HTTP/1.1 200 "), f"expected 200, got: {r1!r}"
    s.sendall(b"BAD\x01 /eggs/a/ HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    r2 = b""
    while True:
        try:
            d = s.recv(4096)
        except socket.timeout:
            break
        if not d:
            break
        r2 += d
    assert r2.startswith(b"HTTP/1.1 400 "), f"expected 400, got: {r2!r}"
    assert b"Connection: close\r\n" in r2, f"expected Connection: close on 400, got: {r2!r}"
finally:
    s.close()

# 3. Request-target control char and obfuscated internal paths are blocked.
ctrl_resp = raw_send(b"GET /eggs/a/\x01 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
assert ctrl_resp.startswith(b"HTTP/1.1 400 "), f"expected 400 on ctrl char, got: {ctrl_resp!r}"

for p in [
    b"/eggs/a/%5f%5feggs/health",
    b"/eggs/a//__eggs/health",
    b"/eggs/a/../__eggs/health",
    b"http://127.0.0.1:18799/_eggs/health",
]:
    r = raw_send(b"GET " + p + b" HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    assert r.startswith(b"HTTP/1.1 400 ") or r.startswith(b"HTTP/1.1 404 "), f"unexpected response for {p!r}: {r!r}"

# 4. Read-only control route blocks cross-origin browser requests without --admin-token.
cors_resp = raw_send(b"GET /_eggs/stats HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example\r\n\r\n")
assert cors_resp.startswith(b"HTTP/1.1 403 "), f"expected 403 on cross-origin /_eggs/stats, got: {cors_resp!r}"
ok_stats = raw_send(b"GET /_eggs/stats HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
assert ok_stats.startswith(b"HTTP/1.1 200 "), f"expected 200 on local /_eggs/stats, got: {ok_stats!r}"

# 5. --max-stored-eggs 2 allows 2 distinct IDs (and repeat access), rejects 3rd with 507.
for path, want in [
    (b"/eggs/one/inc", b"200"),
    (b"/eggs/two/inc", b"200"),
    (b"/eggs/one/inc", b"200"),
    (b"/eggs/three/inc", b"507"),
]:
    r = raw_send(b"POST " + path + b" HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n\r\n")
    assert r.startswith(b"HTTP/1.1 " + want + b" "), f"expected {want!r} for {path!r}, got: {r!r}"

print("security integration ok")
PY
