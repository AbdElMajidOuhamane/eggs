// examples/counter.js
// Stateful Durable Egg backed by per-egg SQLite (`ctx.db`).

let initialized = false;

function ensureSchema(db) {
  if (initialized) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS kv (
      key TEXT PRIMARY KEY,
      val INTEGER NOT NULL
    );
    INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0);
    COMMIT;
  `);
  initialized = true;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);

    const path = req.url.split("?")[0];

    if (req.method === "POST" && path === "/inc") {
      ctx.db.execNoArgs(`UPDATE kv SET val = val + 1 WHERE key = 'count'`);
      const row = ctx.db.row(`SELECT val FROM kv WHERE key = 'count'`);
      return Response.json({ id: ctx.id, count: row.val });
    }

    if (req.method === "POST" && path === "/reset") {
      ctx.db.execNoArgs(`UPDATE kv SET val = 0 WHERE key = 'count'`);
      return Response.json({ id: ctx.id, count: 0 });
    }

    if (req.method === "GET" && (path === "/count" || path === "/")) {
      const row = ctx.db.row(`SELECT val FROM kv WHERE key = 'count'`);
      return Response.json({ id: ctx.id, count: row.val });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
