// examples/kv/index.js
// Per-Egg persistent KV store backed by Fairyfly's CRC-framed KV.open().

const stores = new Map();

function getStore(ctx) {
  let kv = stores.get(ctx.id);
  if (!kv) {
    kv = KV.open(`${ctx.dir}/store.kv`);
    stores.set(ctx.id, kv);
  }
  return kv;
}

export default {
  async fetch(req, ctx) {
    const kv = getStore(ctx);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (path.startsWith("/keys/")) {
      const key = decodeURIComponent(path.slice("/keys/".length));
      if (!key) return Response.json({ error: "key required" }, { status: 400 });

      if (req.method === "PUT") {
        const ttlRaw = parsed.searchParams.get("ttlMs");
        const opts = ttlRaw ? { ttlMs: Math.max(1, Number(ttlRaw)) } : undefined;
        let value = req.text();
        try {
          value = JSON.parse(value);
        } catch {
          // keep plain text
        }
        kv.set(key, value, opts);
        return Response.json({ ok: true, key, value });
      }

      if (req.method === "GET") {
        const entry = kv.getEntry(key);
        if (!entry) return Response.json({ error: "not found", key }, { status: 404 });
        return Response.json(entry);
      }

      if (req.method === "DELETE") {
        const deleted = kv.delete(key);
        return Response.json({ deleted, key });
      }
    }

    if (req.method === "POST" && path.startsWith("/incr/")) {
      const key = decodeURIComponent(path.slice("/incr/".length));
      if (!key) return Response.json({ error: "key required" }, { status: 400 });
      const delta = Number(parsed.searchParams.get("delta") ?? 1);
      const value = kv.incr(key, Number.isFinite(delta) ? Math.trunc(delta) : 1);
      return Response.json({ key, value });
    }

    if (req.method === "GET" && (path === "/list" || path === "/")) {
      const prefix = parsed.searchParams.get("prefix") || undefined;
      const limit = Math.max(1, Math.min(1000, Number(parsed.searchParams.get("limit")) || 100));
      const entries = kv.list({ prefix, limit });
      return Response.json({ egg: ctx.id, entries });
    }

    if (req.method === "GET" && path === "/stats") {
      return Response.json({ egg: ctx.id, stats: kv.stats() });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onHibernate(ctx) {
    const kv = stores.get(ctx.id);
    if (kv) {
      kv.close();
      stores.delete(ctx.id);
    }
  },
};
