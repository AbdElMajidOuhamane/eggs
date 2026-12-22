import { INDEX_HTML } from "./ui.js";

const VALID_STATUSES = new Set(["todo", "doing", "done"]);
const VALID_PRIORITIES = new Set(["low", "normal", "high"]);

const sockets = new Set();
let schemaReady = false;

function ensureSchema(db) {
  if (schemaReady) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS tasks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'todo',
      priority TEXT NOT NULL DEFAULT 'normal',
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS activity (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL,
      detail TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
  `);
  schemaReady = true;
}

function logActivity(db, kind, detail) {
  db.exec(
    "INSERT INTO activity (kind, detail, created_at) VALUES (?, ?, ?)",
    [kind, detail, Date.now()]
  );
}

function getBoard(ctx) {
  ensureSchema(ctx.db);
  const tasks = ctx.db.rows(
    "SELECT id, title, status, priority, created_at FROM tasks ORDER BY id DESC"
  );
  const activity = ctx.db.rows(
    "SELECT id, kind, detail, created_at FROM activity ORDER BY id DESC LIMIT 15"
  );
  return { workspace: ctx.id, tasks, activity };
}

function broadcast(ctx) {
  if (sockets.size === 0) return;
  const payload = JSON.stringify(getBoard(ctx));
  for (const ws of sockets) {
    try {
      ws.send(payload);
    } catch {
      sockets.delete(ws);
    }
  }
}

function jsonResponse(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

function stripQuery(url) {
  const q = url.indexOf("?");
  return q === -1 ? url : url.slice(0, q);
}

function parseTaskId(path) {
  const prefix = "/api/tasks/";
  if (!path.startsWith(prefix)) return null;
  const raw = path.slice(prefix.length);
  if (!/^\d+$/.test(raw)) return null;
  return Number(raw);
}

export default {
  websocket(ctx) {
    return {
      open(ws) {
        sockets.add(ws);
        ws.send(JSON.stringify(getBoard(ctx)));
      },
      message(_ws, _data) {
        // State mutations happen over REST and broadcast to all connected clients.
      },
      close(ws) {
        sockets.delete(ws);
      },
    };
  },

  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const path = stripQuery(req.url || "/");

    if (req.method === "GET" && (path === "/" || path === "")) {
      return new Response(INDEX_HTML, {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8" },
      });
    }

    if (req.method === "GET" && path === "/api/board") {
      return jsonResponse(getBoard(ctx));
    }

    if (req.method === "POST" && path === "/api/tasks") {
      let body;
      try {
        body = await req.json();
      } catch {
        return jsonResponse({ error: "invalid json" }, 400);
      }
      const title = typeof body?.title === "string" ? body.title.trim() : "";
      if (!title) return jsonResponse({ error: "title is required" }, 400);
      const priority = VALID_PRIORITIES.has(body?.priority) ? body.priority : "normal";
      const status = VALID_STATUSES.has(body?.status) ? body.status : "todo";

      ctx.db.exec(
        "INSERT INTO tasks (title, status, priority, created_at) VALUES (?, ?, ?, ?)",
        [title, status, priority, Date.now()]
      );
      logActivity(ctx.db, "created", `Added "${title}" (${priority})`);
      broadcast(ctx);
      return jsonResponse(getBoard(ctx), 201);
    }

    const taskId = parseTaskId(path);
    if (taskId !== null && req.method === "PATCH") {
      const existing = ctx.db.row(
        "SELECT id, title, status, priority FROM tasks WHERE id = ?",
        [taskId]
      );
      if (!existing) return jsonResponse({ error: "task not found" }, 404);

      let body;
      try {
        body = await req.json();
      } catch {
        return jsonResponse({ error: "invalid json" }, 400);
      }

      const nextTitle =
        typeof body?.title === "string" && body.title.trim()
          ? body.title.trim()
          : existing.title;
      const nextStatus = VALID_STATUSES.has(body?.status)
        ? body.status
        : existing.status;
      const nextPriority = VALID_PRIORITIES.has(body?.priority)
        ? body.priority
        : existing.priority;

      ctx.db.exec(
        "UPDATE tasks SET title = ?, status = ?, priority = ? WHERE id = ?",
        [nextTitle, nextStatus, nextPriority, taskId]
      );
      logActivity(ctx.db, "updated", `Task #${taskId} -> ${nextStatus}`);
      broadcast(ctx);
      return jsonResponse(getBoard(ctx));
    }

    if (taskId !== null && req.method === "DELETE") {
      const existing = ctx.db.row("SELECT id, title FROM tasks WHERE id = ?", [taskId]);
      if (!existing) return jsonResponse({ error: "task not found" }, 404);

      ctx.db.exec("DELETE FROM tasks WHERE id = ?", [taskId]);
      logActivity(ctx.db, "deleted", `Removed #${taskId} "${existing.title}"`);
      broadcast(ctx);
      return jsonResponse(getBoard(ctx));
    }

    if (req.method === "POST" && path === "/api/alarm") {
      let body = {};
      try {
        body = await req.json();
      } catch {
        // Optional body; defaults to 5000ms.
      }
      const rawMs = Number(body?.in_ms);
      const inMs = Number.isFinite(rawMs)
        ? Math.min(60000, Math.max(100, Math.trunc(rawMs)))
        : 5000;

      const fireAtMs = ctx.setAlarm(inMs);
      logActivity(ctx.db, "alarm_scheduled", `Auto-archive alarm in ${inMs}ms`);
      broadcast(ctx);
      return jsonResponse({ ok: true, fire_at_ms: fireAtMs, ...getBoard(ctx) });
    }

    return jsonResponse({ error: "not found" }, 404);
  },

  onAlarm(ctx) {
    ensureSchema(ctx.db);
    const doneRow = ctx.db.row(
      "SELECT COUNT(*) AS count FROM tasks WHERE status = 'done'"
    );
    const archivedCount = doneRow ? Number(doneRow.count) : 0;
    if (archivedCount > 0) {
      ctx.db.exec("DELETE FROM tasks WHERE status = 'done'");
    }
    logActivity(
      ctx.db,
      "alarm_archive",
      `Archived ${archivedCount} completed task(s)`
    );
    broadcast(ctx);
  },

  onHibernate(ctx) {
    ensureSchema(ctx.db);
    logActivity(ctx.db, "hibernated", `Workspace "${ctx.id}" hibernated`);
  },
};
