// examples/cron/index.js
// Cron trigger Egg supporting both in-process ff.cron and durable alarm-driven ticks.

const initializedDbs = new WeakSet();
const startedCrons = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS ticks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      mode TEXT NOT NULL,
      at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS durable_cron (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      enabled INTEGER NOT NULL,
      interval_ms INTEGER NOT NULL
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

    if (req.method === "POST" && path === "/start") {
      const body = req.json() ?? {};
      const schedule = typeof body.schedule === "string" && body.schedule ? body.schedule : "@every 100ms";
      if (startedCrons.has(ctx.id)) {
        return Response.json({ ok: true, alreadyStarted: true, schedule: startedCrons.get(ctx.id) });
      }
      ff.cron(`egg-cron-${ctx.id}`, schedule, () => {
        try {
          ctx.db.exec("INSERT INTO ticks (mode, at) VALUES (?, ?)", ["ff.cron", Date.now()]);
        } catch {
          // ignore if database closed during shutdown/hibernation
        }
      });
      startedCrons.set(ctx.id, schedule);
      return Response.json({ ok: true, started: true, schedule });
    }

    if (req.method === "POST" && path === "/durable-start") {
      const body = req.json() ?? {};
      const intervalMs = Math.max(50, Math.min(3_600_000, Math.floor(Number(body.intervalMs) || 150)));
      ctx.db.exec(
        "INSERT INTO durable_cron (id, enabled, interval_ms) VALUES (1, 1, ?) ON CONFLICT(id) DO UPDATE SET enabled = 1, interval_ms = excluded.interval_ms",
        [intervalMs],
      );
      const fireAt = ctx.setAlarm(intervalMs);
      return Response.json({ ok: true, mode: "durable", intervalMs, fireAt });
    }

    if (req.method === "POST" && path === "/durable-stop") {
      ctx.cancelAlarm();
      ctx.db.execNoArgs("UPDATE durable_cron SET enabled = 0 WHERE id = 1");
      return Response.json({ ok: true, stopped: true });
    }

    if (req.method === "GET" && (path === "/ticks" || path === "/")) {
      const ticks = ctx.db.rows("SELECT id, mode, at FROM ticks ORDER BY id ASC");
      const durable = ctx.db.row("SELECT enabled, interval_ms FROM durable_cron WHERE id = 1");
      return Response.json({
        id: ctx.id,
        count: ticks.length,
        durable: durable ? { enabled: durable.enabled === 1, intervalMs: durable.interval_ms } : null,
        ticks,
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onAlarm(ctx) {
    ensureSchema(ctx.db);
    const durable = ctx.db.row("SELECT enabled, interval_ms FROM durable_cron WHERE id = 1");
    if (!durable || durable.enabled !== 1) return;
    ctx.db.exec("INSERT INTO ticks (mode, at) VALUES (?, ?)", ["alarm", Date.now()]);
    ctx.setAlarm(durable.interval_ms);
  },
};
