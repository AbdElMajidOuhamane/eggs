// examples/wsclient/index.js
// Outbound WebSocket client inside an Egg with SQLite transcript logging.

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS transcripts (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      url TEXT NOT NULL,
      sent TEXT NOT NULL,
      received TEXT,
      ok INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function probeWebSocket(url, message, timeoutMs) {
  return new Promise((resolve) => {
    let settled = false;
    let ws;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { if (ws) ws.close(); } catch {}
      resolve(result);
    };

    const timer = setTimeout(() => {
      finish({ ok: false, error: "timeout", received: null });
    }, timeoutMs);

    try {
      ws = new WebSocket(url);
    } catch (err) {
      finish({ ok: false, error: String(err?.message ?? err), received: null });
      return;
    }

    ws.onopen = () => {
      try {
        ws.send(message);
      } catch (err) {
        finish({ ok: false, error: String(err?.message ?? err), received: null });
      }
    };

    ws.onmessage = (ev) => {
      const received = typeof ev.data === "string" ? ev.data : String(ev.data);
      finish({ ok: true, received });
    };

    ws.onerror = (ev) => {
      finish({ ok: false, error: String(ev?.message ?? "websocket error"), received: null });
    };

    ws.onclose = () => {
      if (!settled) finish({ ok: false, error: "closed before reply", received: null });
    };
  });
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/probe") {
      const body = req.json() ?? {};
      const url = typeof body.url === "string" ? body.url.trim() : "";
      const message = typeof body.message === "string" ? body.message : String(body.message ?? "ping");
      const timeoutMs = Math.max(100, Math.min(10000, Math.floor(Number(body.timeoutMs) || 3000)));
      if (!url.startsWith("ws://") && !url.startsWith("wss://")) {
        return Response.json({ error: "url must start with ws:// or wss://" }, { status: 400 });
      }

      const result = await probeWebSocket(url, message, timeoutMs);
      ctx.db.exec(
        "INSERT INTO transcripts (url, sent, received, ok, created_at) VALUES (?, ?, ?, ?, ?)",
        [url, message, result.received, result.ok ? 1 : 0, Date.now()],
      );
      return Response.json({
        egg: ctx.id,
        ok: result.ok,
        sent: message,
        received: result.received,
        error: result.error ?? null,
      }, { status: result.ok ? 200 : 502 });
    }

    if (req.method === "GET" && (path === "/history" || path === "/")) {
      const history = ctx.db.rows(
        "SELECT id, url, sent, received, ok, created_at FROM transcripts ORDER BY id DESC LIMIT 50",
      );
      return Response.json({ egg: ctx.id, history });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
