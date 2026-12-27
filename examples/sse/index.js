// examples/sse/index.js
// Server-Sent Events (SSE) live stream and Last-Event-ID replay backed by SQLite.

const initializedDbs = new WeakSet();
const subscribers = new Map();

function getHeader(headers, name) {
  if (!headers) return null;
  if (typeof headers.get === "function") return headers.get(name);
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return headers[k];
  }
  return null;
}

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS sse_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      event TEXT NOT NULL,
      data TEXT NOT NULL,
      created_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function getSubscribers(eggId) {
  let set = subscribers.get(eggId);
  if (!set) {
    set = new Set();
    subscribers.set(eggId, set);
  }
  return set;
}

function formatSseFrame(id, event, dataJson) {
  return `id: ${id}\nevent: ${event}\ndata: ${dataJson}\n\n`;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/publish") {
      const body = req.json() ?? {};
      const event = typeof body.event === "string" && body.event.trim() ? body.event.trim() : "message";
      const dataJson = JSON.stringify(body.data ?? null);
      const createdAt = Date.now();
      ctx.db.exec(
        "INSERT INTO sse_events (event, data, created_at) VALUES (?, ?, ?)",
        [event, dataJson, createdAt],
      );
      const inserted = ctx.db.row("SELECT last_insert_rowid() AS id");
      const frame = formatSseFrame(inserted.id, event, dataJson);
      const subs = getSubscribers(ctx.id);
      for (const ctrl of [...subs]) {
        try {
          ctrl.enqueue(frame);
        } catch {
          subs.delete(ctrl);
        }
      }
      return Response.json({ id: inserted.id, event, data: body.data ?? null }, { status: 201 });
    }

    if (req.method === "GET" && path === "/events") {
      const rawAfter = getHeader(req.headers, "last-event-id") ?? parsed.searchParams.get("lastEventId") ?? "0";
      const afterId = Math.max(0, Math.floor(Number(rawAfter) || 0));
      const once = parsed.searchParams.get("once") === "1";
      const replayRows = ctx.db.rows(
        "SELECT id, event, data FROM sse_events WHERE id > ? ORDER BY id ASC LIMIT 200",
        [afterId],
      );
      const frames = replayRows.map((r) => formatSseFrame(r.id, r.event, r.data));

      if (once) {
        let idx = 0;
        const stream = new ReadableStream({
          pull(controller) {
            if (idx < frames.length) {
              controller.enqueue(frames[idx++]);
            } else {
              controller.close();
            }
          },
        });
        return new Response(stream, {
          status: 200,
          headers: {
            "content-type": "text/event-stream; charset=utf-8",
            "cache-control": "no-cache",
          },
        });
      }

      const subs = getSubscribers(ctx.id);
      let idx = 0;
      const stream = new ReadableStream({
        start(controller) {
          subs.add(controller);
        },
        pull(controller) {
          if (idx < frames.length) {
            controller.enqueue(frames[idx++]);
          }
        },
      });
      return new Response(stream, {
        status: 200,
        headers: {
          "content-type": "text/event-stream; charset=utf-8",
          "cache-control": "no-cache",
        },
      });
    }

    if (req.method === "GET" && (path === "/history" || path === "/")) {
      const rows = ctx.db.rows(
        "SELECT id, event, data, created_at FROM sse_events ORDER BY id ASC LIMIT 200",
      );
      return Response.json({
        egg: ctx.id,
        events: rows.map((r) => ({
          id: r.id,
          event: r.event,
          data: JSON.parse(r.data),
          createdAt: r.created_at,
        })),
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onHibernate(ctx) {
    const subs = subscribers.get(ctx.id);
    if (subs) {
      for (const ctrl of subs) {
        try { ctrl.close(); } catch {}
      }
      subs.clear();
      subscribers.delete(ctx.id);
    }
  },
};
