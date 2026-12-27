// examples/workflow/index.js
// Durable multi-step workflow runner backed by SQLite steps + alarm resumption.

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS runs (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      items TEXT NOT NULL,
      status TEXT NOT NULL,
      report TEXT,
      async_step INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS steps (
      run_id TEXT NOT NULL,
      name TEXT NOT NULL,
      output TEXT NOT NULL,
      completed_at INTEGER NOT NULL,
      PRIMARY KEY (run_id, name)
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

function getStep(db, runId, name) {
  const row = db.row("SELECT output FROM steps WHERE run_id = ? AND name = ?", [runId, name]);
  return row ? JSON.parse(row.output) : null;
}

function runStep(db, runId, name, fn) {
  const existing = getStep(db, runId, name);
  if (existing !== null) return existing;
  const output = fn();
  db.exec(
    "INSERT OR REPLACE INTO steps (run_id, name, output, completed_at) VALUES (?, ?, ?, ?)",
    [runId, name, JSON.stringify(output), Date.now()],
  );
  return output;
}

function executeRemaining(ctx, runId) {
  const run = ctx.db.row("SELECT id, title, items FROM runs WHERE id = ?", [runId]);
  if (!run) return null;
  const items = JSON.parse(run.items);

  const collected = runStep(ctx.db, runId, "collect", () => ({
    count: items.length,
    items,
  }));

  const computed = runStep(ctx.db, runId, "compute", () => {
    const sum = collected.items.reduce((a, b) => a + b, 0);
    const avg = collected.count > 0 ? sum / collected.count : 0;
    return { sum, avg };
  });

  const report = runStep(ctx.db, runId, "report", () => ({
    runId,
    title: run.title,
    count: collected.count,
    sum: computed.sum,
    avg: computed.avg,
    generatedAt: Date.now(),
  }));

  ctx.db.exec(
    "UPDATE runs SET status = 'completed', report = ?, updated_at = ? WHERE id = ?",
    [JSON.stringify(report), Date.now(), runId],
  );
  return report;
}

function loadRun(db, runId) {
  const row = db.row(
    "SELECT id, title, status, report, async_step, created_at, updated_at FROM runs WHERE id = ?",
    [runId],
  );
  if (!row) return null;
  const steps = db.rows(
    "SELECT name, output, completed_at FROM steps WHERE run_id = ? ORDER BY completed_at ASC",
    [runId],
  );
  return {
    id: row.id,
    title: row.title,
    status: row.status,
    asyncStep: row.async_step === 1,
    report: row.report ? JSON.parse(row.report) : null,
    steps: steps.map((s) => ({ name: s.name, output: JSON.parse(s.output), completedAt: s.completed_at })),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/run") {
      const body = req.json() ?? {};
      const runId = typeof body.id === "string" && body.id ? body.id : crypto.randomUUID();
      const title = typeof body.title === "string" && body.title ? body.title : "Report";
      const items = Array.isArray(body.items) && body.items.every((x) => typeof x === "number" && Number.isFinite(x))
        ? body.items
        : [10, 20, 30];
      const asyncStep = body.asyncStep === true;
      const now = Date.now();

      ctx.db.exec(
        "INSERT OR REPLACE INTO runs (id, title, items, status, report, async_step, created_at, updated_at) VALUES (?, ?, ?, 'running', NULL, ?, ?, ?)",
        [runId, title, JSON.stringify(items), asyncStep ? 1 : 0, now, now],
      );

      if (asyncStep) {
        runStep(ctx.db, runId, "collect", () => ({ count: items.length, items }));
        ctx.db.exec("UPDATE runs SET status = 'waiting_alarm', updated_at = ? WHERE id = ?", [Date.now(), runId]);
        ctx.setAlarm(80);
        return Response.json(loadRun(ctx.db, runId), { status: 202 });
      }

      executeRemaining(ctx, runId);
      return Response.json(loadRun(ctx.db, runId), { status: 200 });
    }

    if (req.method === "GET" && path.startsWith("/runs/")) {
      const runId = decodeURIComponent(path.slice("/runs/".length));
      const run = loadRun(ctx.db, runId);
      if (!run) return Response.json({ error: "not found", runId }, { status: 404 });
      return Response.json(run);
    }

    if (req.method === "GET" && (path === "/runs" || path === "/")) {
      const rows = ctx.db.rows("SELECT id, title, status, created_at, updated_at FROM runs ORDER BY created_at DESC");
      return Response.json({ egg: ctx.id, runs: rows });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onAlarm(ctx) {
    ensureSchema(ctx.db);
    const waiting = ctx.db.rows("SELECT id FROM runs WHERE status = 'waiting_alarm' ORDER BY created_at ASC");
    for (const row of waiting) {
      executeRemaining(ctx, row.id);
    }
  },
};
