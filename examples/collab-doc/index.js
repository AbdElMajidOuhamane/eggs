// examples/collab-doc/index.js
// Real-time collaborative document with optimistic concurrency, revisions, and WebSocket sync.

const initializedDbs = new WeakSet();
const docPeers = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS doc_state (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      version INTEGER NOT NULL,
      content TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );
    INSERT OR IGNORE INTO doc_state (id, version, content, updated_at) VALUES (1, 0, '', 0);
    CREATE TABLE IF NOT EXISTS revisions (
      version INTEGER PRIMARY KEY,
      author TEXT NOT NULL,
      content TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

function getPeers(eggId) {
  let set = docPeers.get(eggId);
  if (!set) {
    set = new Set();
    docPeers.set(eggId, set);
  }
  return set;
}

function broadcast(eggId, payload) {
  const raw = JSON.stringify(payload);
  const peers = getPeers(eggId);
  for (const ws of peers) {
    try { ws.send(raw); } catch {}
  }
}

export default {
  websocket: (ctx) => {
    ensureSchema(ctx.db);
    const peers = getPeers(ctx.id);
    return {
      open(ws) {
        peers.add(ws);
        const state = ctx.db.row("SELECT version, content FROM doc_state WHERE id = 1");
        ws.send(JSON.stringify({
          type: "sync",
          version: state ? state.version : 0,
          content: state ? state.content : "",
        }));
      },
      message(ws, data) {
        ws.send(JSON.stringify({ type: "ack", len: typeof data === "string" ? data.length : 0 }));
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

    if (req.method === "GET" && (path === "/" || path === "/doc")) {
      const state = ctx.db.row("SELECT version, content, updated_at FROM doc_state WHERE id = 1");
      return Response.json({
        id: ctx.id,
        version: state.version,
        content: state.content,
        updatedAt: state.updated_at,
        connected: getPeers(ctx.id).size,
      });
    }

    if (req.method === "POST" && path === "/edit") {
      const body = req.json() ?? {};
      if (typeof body.content !== "string" || typeof body.expectedVersion !== "number") {
        return Response.json({ error: "content (string) and expectedVersion (number) required" }, { status: 400 });
      }
      const current = ctx.db.row("SELECT version FROM doc_state WHERE id = 1");
      if (body.expectedVersion !== current.version) {
        return Response.json({ error: "version_conflict", currentVersion: current.version }, { status: 409 });
      }
      const author = typeof body.author === "string" && body.author.trim() ? body.author.trim() : "anonymous";
      const nextVersion = current.version + 1;
      const now = Date.now();
      ctx.db.execNoArgs("BEGIN");
      ctx.db.exec(
        "UPDATE doc_state SET version = ?, content = ?, updated_at = ? WHERE id = 1",
        [nextVersion, body.content, now],
      );
      ctx.db.exec(
        "INSERT INTO revisions (version, author, content, created_at) VALUES (?, ?, ?, ?)",
        [nextVersion, author, body.content, now],
      );
      ctx.db.execNoArgs("COMMIT");

      const update = { type: "update", version: nextVersion, author, content: body.content };
      broadcast(ctx.id, update);
      return Response.json({ version: nextVersion, author, content: body.content });
    }

    if (req.method === "GET" && path === "/revisions") {
      const revisions = ctx.db.rows(
        "SELECT version, author, content, created_at FROM revisions ORDER BY version ASC",
      );
      return Response.json({ id: ctx.id, revisions });
    }

    if (req.method === "POST" && path.startsWith("/revert/")) {
      const targetVersion = Number(path.slice("/revert/".length));
      if (!Number.isInteger(targetVersion) || targetVersion <= 0) {
        return Response.json({ error: "invalid version" }, { status: 400 });
      }
      const rev = ctx.db.row("SELECT content FROM revisions WHERE version = ?", [targetVersion]);
      if (!rev) return Response.json({ error: "revision not found" }, { status: 404 });
      const current = ctx.db.row("SELECT version FROM doc_state WHERE id = 1");
      const nextVersion = current.version + 1;
      const now = Date.now();
      const author = `revert:${targetVersion}`;
      ctx.db.execNoArgs("BEGIN");
      ctx.db.exec(
        "UPDATE doc_state SET version = ?, content = ?, updated_at = ? WHERE id = 1",
        [nextVersion, rev.content, now],
      );
      ctx.db.exec(
        "INSERT INTO revisions (version, author, content, created_at) VALUES (?, ?, ?, ?)",
        [nextVersion, author, rev.content, now],
      );
      ctx.db.execNoArgs("COMMIT");

      broadcast(ctx.id, { type: "update", version: nextVersion, author, content: rev.content });
      return Response.json({ version: nextVersion, revertedTo: targetVersion, content: rev.content });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
