// examples/rpc/index.js
// Egg-to-Egg JS RPC via a Proxy stub over POST /__rpc.

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS memory (
      key TEXT PRIMARY KEY,
      val TEXT NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function createStub(baseUrl, targetId, app) {
  const cleanBase = baseUrl.replace(/\/+$/, "");
  const prefix = app ? `/apps/${encodeURIComponent(app)}` : "";
  const url = `${cleanBase}${prefix}/eggs/${encodeURIComponent(targetId)}/__rpc`;
  return new Proxy({}, {
    get(_target, method) {
      return async (...args) => {
        const res = await fetch(url, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ method: String(method), args }),
        });
        const data = await res.json();
        if (!res.ok) throw new Error(data.error || `RPC failed (${res.status})`);
        return data.result;
      };
    },
  });
}

function createMethods(ctx) {
  return {
    ping() {
      return { ok: true, from: ctx.id };
    },
    add(a, b) {
      return Number(a) + Number(b);
    },
    multiply(a, b) {
      return Number(a) * Number(b);
    },
    remember(key, val) {
      ctx.db.exec(
        "INSERT INTO memory (key, val) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET val = excluded.val",
        [String(key), JSON.stringify(val ?? null)],
      );
      return { stored: true, key: String(key) };
    },
    recall(key) {
      const row = ctx.db.row("SELECT val FROM memory WHERE key = ?", [String(key)]);
      return row ? JSON.parse(row.val) : null;
    },
  };
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/__rpc") {
      const body = req.json() ?? {};
      const methods = createMethods(ctx);
      const name = typeof body.method === "string" ? body.method : "";
      if (!Object.prototype.hasOwnProperty.call(methods, name)) {
        return Response.json({ error: `unknown rpc method: ${name}` }, { status: 404 });
      }
      const args = Array.isArray(body.args) ? body.args : [];
      const result = await methods[name](...args);
      return Response.json({ result });
    }

    if (req.method === "POST" && path.startsWith("/call/")) {
      const parts = path.slice("/call/".length).split("/");
      if (parts.length !== 2 || !parts[0] || !parts[1]) {
        return Response.json({ error: "use POST /call/:target/:method" }, { status: 400 });
      }
      const [target, method] = parts;
      const body = req.json() ?? {};
      const args = Array.isArray(body.args) ? body.args : [];
      const base = typeof body.base === "string" && body.base ? body.base : "http://127.0.0.1:8787";
      const app = typeof body.app === "string" && body.app ? body.app : null;
      try {
        const stub = createStub(base, decodeURIComponent(target), app);
        const result = await stub[decodeURIComponent(method)](...args);
        return Response.json({ caller: ctx.id, target, method, result });
      } catch (err) {
        return Response.json({ error: String(err?.message ?? err) }, { status: 502 });
      }
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
