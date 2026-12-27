// examples/ratelimit/index.js
// Per-Egg fixed-window RateLimiter, LRU+TTL Cache, and SQLite audit stats.

const initializedDbs = new WeakSet();
const states = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS stats (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      allowed_total INTEGER NOT NULL,
      blocked_total INTEGER NOT NULL
    );
    INSERT OR IGNORE INTO stats (id, allowed_total, blocked_total) VALUES (1, 0, 0);
    COMMIT;
  `);
  initializedDbs.add(db);
}

function getState(eggId) {
  let st = states.get(eggId);
  if (!st) {
    st = {
      limiters: new Map(),
      cache: new Cache({ maxSize: 256, defaultTtlMs: 30_000 }),
    };
    states.set(eggId, st);
  }
  return st;
}

function getLimiter(st, maxRequests, windowMs) {
  const sig = `${maxRequests}:${windowMs}`;
  let lim = st.limiters.get(sig);
  if (!lim) {
    lim = new RateLimiter({ maxRequests, windowMs, maxKeys: 1024 });
    st.limiters.set(sig, lim);
  }
  return lim;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const st = getState(ctx.id);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/check") {
      const body = req.json() ?? {};
      const key = typeof body.key === "string" && body.key ? body.key : "default";
      const maxRequests = Math.max(1, Math.min(10_000, Math.floor(Number(body.maxRequests) || 3)));
      const windowMs = Math.max(100, Math.min(3_600_000, Math.floor(Number(body.windowMs) || 60_000)));
      const res = getLimiter(st, maxRequests, windowMs).check(key);
      if (res.allowed) {
        ctx.db.execNoArgs("UPDATE stats SET allowed_total = allowed_total + 1 WHERE id = 1");
      } else {
        ctx.db.execNoArgs("UPDATE stats SET blocked_total = blocked_total + 1 WHERE id = 1");
      }
      return Response.json(res, { status: res.allowed ? 200 : 429 });
    }

    if (req.method === "POST" && path === "/reset") {
      const body = req.json() ?? {};
      const key = typeof body.key === "string" && body.key ? body.key : "default";
      for (const lim of st.limiters.values()) {
        lim.reset(key);
      }
      return Response.json({ ok: true, key });
    }

    if (path.startsWith("/cache/")) {
      const key = decodeURIComponent(path.slice("/cache/".length));
      if (!key) return Response.json({ error: "key required" }, { status: 400 });

      if (req.method === "PUT") {
        const body = req.json() ?? {};
        const ttlMs = body.ttlMs !== undefined ? Math.max(1, Math.floor(Number(body.ttlMs))) : undefined;
        if (ttlMs !== undefined) {
          st.cache.set(key, body.value, ttlMs);
        } else {
          st.cache.set(key, body.value);
        }
        return Response.json({ ok: true, key, value: body.value });
      }

      if (req.method === "GET") {
        if (!st.cache.has(key)) {
          return Response.json({ error: "cache miss", key }, { status: 404 });
        }
        return Response.json({ key, value: st.cache.get(key) });
      }
    }

    if (req.method === "GET" && (path === "/stats" || path === "/")) {
      const row = ctx.db.row("SELECT allowed_total, blocked_total FROM stats WHERE id = 1");
      return Response.json({
        egg: ctx.id,
        allowedTotal: row ? row.allowed_total : 0,
        blockedTotal: row ? row.blocked_total : 0,
        cacheSize: st.cache.size,
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onHibernate(ctx) {
    const st = states.get(ctx.id);
    if (st) {
      st.cache.clear();
      st.limiters.clear();
      states.delete(ctx.id);
    }
  },
};
