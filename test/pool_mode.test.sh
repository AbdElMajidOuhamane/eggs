#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
EGGS="./zig-out/bin/eggs"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eggs-pool.XXXXXX")
DAEMON_PID=""

cleanup() {
    if [ -n "$DAEMON_PID" ]; then
        kill "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT HUP INT TERM

cat > "$TMP_DIR/pool_counter.js" <<'EOF'
const readyDbs = new WeakSet();
function ensureSchema(db) {
  if (readyDbs.has(db)) return;
  db.execNoArgs("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, val INTEGER NOT NULL)");
  db.execNoArgs("INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0)");
  readyDbs.add(db);
}
export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const path = req.url.split("?")[0];
    if (req.method === "POST" && path === "/inc") {
      ctx.db.execNoArgs("UPDATE kv SET val = val + 1 WHERE key = 'count'");
      const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
      return Response.json({ id: ctx.id, count: row.val });
    }
    const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
    return Response.json({ id: ctx.id, count: row.val });
  },
};
EOF

"$EGGS" \
    --host 127.0.0.1 \
    --port 18796 \
    --base-port 30200 \
    --data-dir "$TMP_DIR/data" \
    --entry "$TMP_DIR/pool_counter.js" \
    --idle-ms 60000 \
    --isolation pool \
    --pool-workers 2 \
    --admin-token pool_tok_123 \
    > "$TMP_DIR/daemon.log" 2>&1 &
DAEMON_PID=$!

i=0
while [ "$i" -lt 40 ]; do
    if curl -sf http://127.0.0.1:18796/_eggs/health >/dev/null 2>&1; then break; fi
    i=$((i + 1))
    sleep 0.1
done

curl -sf -X POST http://127.0.0.1:18796/eggs/p1/inc | grep -q '"count":1'
curl -sf -X POST http://127.0.0.1:18796/eggs/p1/inc | grep -q '"count":2'
curl -sf -X POST http://127.0.0.1:18796/eggs/p2/inc | grep -q '"count":1'
curl -sf -X POST http://127.0.0.1:18796/eggs/p3/inc | grep -q '"count":1'

# Confirm local lease file was acquired while warm and released on hibernate.
grep -q 'state=active' "$TMP_DIR/data/eggs/p1/lease.txt"

# Hibernate p1; p2 and p3 remain warm and isolated.
sleep 0.1
curl -sf -X POST -H "Authorization: Bearer pool_tok_123" http://127.0.0.1:18796/_eggs/hibernate/p1 >/dev/null
grep -q 'state=hibernated' "$TMP_DIR/data/eggs/p1/lease.txt"
curl -sf http://127.0.0.1:18796/eggs/p2/ | grep -q '"count":1'
curl -sf http://127.0.0.1:18796/eggs/p3/ | grep -q '"count":1'

# Wake p1 and confirm persisted SQLite state.
curl -sf http://127.0.0.1:18796/eggs/p1/ | grep -q '"count":2'

echo "pool_mode integration ok"
