// examples/counter/index.js
// SQLite-backed Durable Egg counter.

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS kv (
      key TEXT PRIMARY KEY,
      val INTEGER NOT NULL
    );
    INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0);
    COMMIT;
  `);
  initializedDbs.add(db);
}

function parseDelta(parsed) {
  const raw = parsed.searchParams.get("by");
  if (raw === null || raw === "") return 1;
  const n = Math.floor(Number(raw));
  if (!Number.isFinite(n) || n <= 0) return null;
  return n;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && (path === "/inc" || path === "/increment")) {
      const by = parseDelta(parsed);
      if (by === null) return Response.json({ error: "invalid by" }, { status: 400 });
      ctx.db.exec("UPDATE kv SET val = val + ? WHERE key = 'count'", [by]);
      const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
      return Response.json({ id: ctx.id, count: row.val });
    }

    if (req.method === "POST" && (path === "/dec" || path === "/decrement")) {
      const by = parseDelta(parsed);
      if (by === null) return Response.json({ error: "invalid by" }, { status: 400 });
      ctx.db.exec("UPDATE kv SET val = val - ? WHERE key = 'count'", [by]);
      const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
      return Response.json({ id: ctx.id, count: row.val });
    }

    if (req.method === "POST" && path === "/reset") {
      ctx.db.execNoArgs("UPDATE kv SET val = 0 WHERE key = 'count'");
      return Response.json({ id: ctx.id, count: 0 });
    }

    if (req.method === "GET" && (path === "/count" || path === "/")) {
      const row = ctx.db.row("SELECT val FROM kv WHERE key = 'count'");
      return Response.json({ id: ctx.id, count: row.val });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
