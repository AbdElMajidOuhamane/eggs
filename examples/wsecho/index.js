// examples/wsecho/index.js
// WebSocket echo & broadcast Egg with SQLite history and hibernation support.

const initializedDbs = new WeakSet();
const roomPeers = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      body TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function getPeers(eggId) {
  let set = roomPeers.get(eggId);
  if (!set) {
    set = new Set();
    roomPeers.set(eggId, set);
  }
  return set;
}

export default {
  websocket: (ctx) => {
    ensureSchema(ctx.db);
    const peers = getPeers(ctx.id);
    return {
      open(ws) {
        peers.add(ws);
      },
      message(ws, data) {
        ensureSchema(ctx.db);
        const text = typeof data === "string" ? data : String(data);
        ctx.db.exec("INSERT INTO messages (body, created_at) VALUES (?, ?)", [text, Date.now()]);
        const out = `[${ctx.id}] ${text}`;
        for (const peer of peers) {
          peer.send(out);
        }
      },
      close(ws) {
        peers.delete(ws);
      },
    };
  },

  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "GET" && path === "/history") {
      const messages = ctx.db.rows("SELECT id, body, created_at FROM messages ORDER BY id ASC");
      return Response.json({ id: ctx.id, messages });
    }

    if (req.method === "GET" && path === "/") {
      return Response.json({
        id: ctx.id,
        websocket: true,
        connected: getPeers(ctx.id).size,
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
