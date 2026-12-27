// examples/alarm/index.js
// Durable Alarm Egg backed by SQLite state and ctx.setAlarm()/ctx.cancelAlarm().

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS pending_alarm (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      note TEXT NOT NULL,
      scheduled_at INTEGER NOT NULL,
      fire_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS alarm_log (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      note TEXT NOT NULL,
      scheduled_at INTEGER,
      fired_at INTEGER NOT NULL
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/schedule") {
      const body = req.json() ?? {};
      const delayMs = Math.max(0, Math.min(86_400_000, Math.floor(Number(body.delayMs) || 200)));
      const note = typeof body.note === "string" && body.note ? body.note : "scheduled-alarm";
      const scheduledAt = Date.now();
      const fireAt = ctx.setAlarm(delayMs);
      ctx.db.exec(
        `INSERT INTO pending_alarm (id, note, scheduled_at, fire_at)
         VALUES (1, ?, ?, ?)
         ON CONFLICT(id) DO UPDATE SET
           note = excluded.note,
           scheduled_at = excluded.scheduled_at,
           fire_at = excluded.fire_at`,
        [note, scheduledAt, fireAt],
      );
      return Response.json({ ok: true, note, scheduledAt, fireAt, delayMs });
    }

    if (req.method === "DELETE" && path === "/schedule") {
      ctx.cancelAlarm();
      ctx.db.execNoArgs("DELETE FROM pending_alarm WHERE id = 1");
      return Response.json({ ok: true, cancelled: true });
    }

    if (req.method === "GET" && (path === "/status" || path === "/")) {
      const pending = ctx.db.row("SELECT note, scheduled_at, fire_at FROM pending_alarm WHERE id = 1");
      const history = ctx.db.rows("SELECT id, note, scheduled_at, fired_at FROM alarm_log ORDER BY id ASC");
      return Response.json({
        id: ctx.id,
        firedCount: history.length,
        pending: pending || null,
        history,
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onAlarm(ctx) {
    ensureSchema(ctx.db);
    const pending = ctx.db.row("SELECT note, scheduled_at FROM pending_alarm WHERE id = 1");
    ctx.db.exec(
      "INSERT INTO alarm_log (note, scheduled_at, fired_at) VALUES (?, ?, ?)",
      [pending ? pending.note : "alarm", pending ? pending.scheduled_at : null, Date.now()],
    );
    ctx.db.execNoArgs("DELETE FROM pending_alarm WHERE id = 1");
  },
};
