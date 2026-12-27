// examples/async/index.js
// Async timers paired with durable per-Egg SQLite storage.

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS kv (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL,
      detail TEXT NOT NULL,
      at INTEGER NOT NULL
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function clampMs(raw, fallback) {
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(0, Math.min(2000, Math.floor(n)));
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/sleep") {
      const ms = clampMs(parsed.searchParams.get("ms"), 50);
      const started = Date.now();
      await sleep(ms);
      const elapsedMs = Date.now() - started;
      ctx.db.exec(
        "INSERT INTO events (kind, detail, at) VALUES (?, ?, ?)",
        ["sleep", `requested=${ms} elapsed=${elapsedMs}`, Date.now()],
      );
      return Response.json({ egg: ctx.id, requestedMs: ms, elapsedMs });
    }

    if (req.method === "POST" && path === "/put") {
      const body = req.json() ?? {};
      if (typeof body.key !== "string" || !body.key) {
        return Response.json({ error: "key is required" }, { status: 400 });
      }
      const delayMs = clampMs(body.delayMs ?? 0, 0);
      if (delayMs > 0) await sleep(delayMs);
      const serialized = JSON.stringify(body.value ?? null);
      const now = Date.now();
      ctx.db.exec(
        "INSERT INTO kv (key, value, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
        [body.key, serialized, now],
      );
      ctx.db.exec(
        "INSERT INTO events (kind, detail, at) VALUES (?, ?, ?)",
        ["put", `${body.key} (delay=${delayMs})`, now],
      );
      return Response.json({ ok: true, key: body.key, delayMs, updatedAt: now });
    }

    if (req.method === "GET" && path === "/get") {
      const key = parsed.searchParams.get("key") || "";
      if (!key) return Response.json({ error: "key query param required" }, { status: 400 });
      const row = ctx.db.row("SELECT key, value, updated_at FROM kv WHERE key = ?", [key]);
      if (!row) return Response.json({ error: "not found", key }, { status: 404 });
      return Response.json({
        key: row.key,
        value: JSON.parse(row.value),
        updatedAt: row.updated_at,
      });
    }

    if (req.method === "GET" && (path === "/events" || path === "/")) {
      const events = ctx.db.rows("SELECT id, kind, detail, at FROM events ORDER BY id DESC LIMIT 50");
      return Response.json({ egg: ctx.id, events });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
