// examples/d1/index.js
// Relational SQLite guestbook (D1-style CRUD on ctx.db).

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS guestbook (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      author TEXT NOT NULL,
      message TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "GET" && (path === "/" || path === "/entries")) {
      const entries = ctx.db.rows(
        "SELECT id, author, message, created_at FROM guestbook ORDER BY id DESC LIMIT 100",
      );
      return Response.json({ egg: ctx.id, entries });
    }

    if (req.method === "POST" && path === "/entries") {
      const body = req.json() ?? {};
      const author = typeof body.author === "string" ? body.author.trim() : "";
      const message = typeof body.message === "string" ? body.message.trim() : "";
      if (!author || !message) {
        return Response.json({ error: "author and message are required" }, { status: 400 });
      }
      const createdAt = Date.now();
      ctx.db.exec(
        "INSERT INTO guestbook (author, message, created_at) VALUES (?, ?, ?)",
        [author, message, createdAt],
      );
      const inserted = ctx.db.row("SELECT last_insert_rowid() AS id");
      return Response.json(
        { id: inserted.id, author, message, created_at: createdAt },
        { status: 201 },
      );
    }

    if (req.method === "DELETE" && path.startsWith("/entries/")) {
      const id = Number(path.slice("/entries/".length));
      if (!Number.isInteger(id) || id <= 0) {
        return Response.json({ error: "invalid id" }, { status: 400 });
      }
      const existing = ctx.db.row("SELECT id FROM guestbook WHERE id = ?", [id]);
      if (!existing) return Response.json({ error: "not found" }, { status: 404 });
      ctx.db.exec("DELETE FROM guestbook WHERE id = ?", [id]);
      return Response.json({ deleted: true, id });
    }

    if (req.method === "GET" && path === "/stats") {
      const row = ctx.db.row("SELECT COUNT(*) AS count FROM guestbook");
      return Response.json({ egg: ctx.id, count: row ? row.count : 0 });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
