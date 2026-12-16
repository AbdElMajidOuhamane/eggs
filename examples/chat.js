// examples/chat.js
// Stateful WebSocket + SQLite + Alarm Egg example.

const peers = new Set();
let initialized = false;
let lastCtx = null;

function ensureSchema(db) {
  if (initialized) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      body TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  `);
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS meta (
      key TEXT PRIMARY KEY,
      val INTEGER NOT NULL
    )
  `);
  db.execNoArgs(`INSERT OR IGNORE INTO meta (key, val) VALUES ('alarms_run', 0)`);
  initialized = true;
}

export default {
  websocket: (ctx) => {
    lastCtx = ctx;
    ensureSchema(ctx.db);
    return {
      open(ws) {
        peers.add(ws);
      },
      message(ws, data) {
        ensureSchema(ctx.db);
        const text = typeof data === "string" ? data : String(data);
        ctx.db.exec("INSERT INTO messages (body, created_at) VALUES (?, ?)", [text, Date.now()]);
        for (const peer of peers) {
          peer.send(`[${ctx.id}] ${text}`);
        }
      },
      close(ws) {
        peers.delete(ws);
      },
    };
  },

  async fetch(req, ctx) {
    lastCtx = ctx;
    ensureSchema(ctx.db);
    const path = req.url.split("?")[0];

    if (req.method === "GET" && path === "/history") {
      const rows = ctx.db.rows("SELECT id, body, created_at FROM messages ORDER BY id ASC");
      const alarmRow = ctx.db.row("SELECT val FROM meta WHERE key = 'alarms_run'");
      return Response.json({ id: ctx.id, messages: rows, alarms_run: alarmRow.val });
    }

    if (req.method === "POST" && path === "/echo") {
      const text = req.text();
      return Response.json({ id: ctx.id, len: text.length });
    }

    if (req.method === "GET" && path.startsWith("/big")) {
      const payload = "x".repeat(150 * 1024);
      return new Response(payload, { status: 200 });
    }

    if (req.method === "POST" && path === "/schedule") {
      const body = req.json() ?? {};
      const fireAt = ctx.setAlarm(body.in_ms ?? 500);
      return Response.json({ ok: true, fire_at_ms: fireAt });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onAlarm(ctx) {
    ensureSchema(ctx.db);
    ctx.db.execNoArgs("UPDATE meta SET val = val + 1 WHERE key = 'alarms_run'");
  },
};
