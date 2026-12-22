// bench/vs-workerd/workerd/counter.js
// SQLite-backed Durable Object counter matching examples/counter.js.

export class Counter {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.initialized = false;
  }

  ensureSchema() {
    if (this.initialized) return;
    this.ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS kv (
        key TEXT PRIMARY KEY,
        val INTEGER NOT NULL
      )
    `);
    this.ctx.storage.sql.exec(`INSERT OR IGNORE INTO kv (key, val) VALUES ('count', 0)`);
    this.initialized = true;
  }

  async fetch(req) {
    this.ensureSchema();
    const url = new URL(req.url);
    const path = url.pathname;
    const id = req.headers.get("X-Egg-Id") || "default";

    if (req.method === "POST" && path === "/inc") {
      this.ctx.storage.sql.exec(`UPDATE kv SET val = val + 1 WHERE key = 'count'`);
      const row = this.ctx.storage.sql.exec(`SELECT val FROM kv WHERE key = 'count'`).one();
      return Response.json({ id, count: row.val });
    }

    if (req.method === "POST" && path === "/reset") {
      this.ctx.storage.sql.exec(`UPDATE kv SET val = 0 WHERE key = 'count'`);
      return Response.json({ id, count: 0 });
    }

    if (req.method === "GET" && (path === "/count" || path === "/")) {
      const row = this.ctx.storage.sql.exec(`SELECT val FROM kv WHERE key = 'count'`).one();
      return Response.json({ id, count: row.val });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  }
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (url.pathname === "/_eggs/health" || url.pathname === "/_health") {
      return Response.json({ ok: true });
    }

    // Route /eggs/<id>/<action...> -> Durable Object <id>
    const prefix = "/eggs/";
    if (!url.pathname.startsWith(prefix)) {
      return Response.json({ error: "not found" }, { status: 404 });
    }
    const rest = url.pathname.slice(prefix.length);
    const slash = rest.indexOf("/");
    const id = slash === -1 ? rest : rest.slice(0, slash);
    const subPath = slash === -1 ? "/" : rest.slice(slash);
    if (!id) {
      return Response.json({ error: "missing id" }, { status: 400 });
    }

    const stub = env.COUNTER.get(env.COUNTER.idFromName(id));
    const fwdUrl = new URL(subPath + url.search, url.origin);
    const headers = new Headers(req.headers);
    headers.set("X-Egg-Id", id);
    return stub.fetch(new Request(fwdUrl.toString(), {
      method: req.method,
      headers,
      body: req.body,
    }));
  },
};
