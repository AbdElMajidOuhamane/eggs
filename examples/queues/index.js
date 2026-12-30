// examples/queues/index.js
// Per-Egg durable job queue with retries, backoff, and dead-letter queue.

const initializedDbs = new WeakSet();
const queues = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS processed_jobs (
      id INTEGER PRIMARY KEY,
      payload TEXT NOT NULL,
      attempts INTEGER NOT NULL,
      processed_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function getQueueState(ctx) {
  ensureSchema(ctx.db);
  let state = queues.get(ctx.id);
  if (!state) {
    const q = Queue.open(`${ctx.dir}/queue.db`, {
      pollIntervalMs: 25,
      defaultMaxRetries: 2,
      baseBackoffMs: 40,
      maxBackoffMs: 120,
      visibilityTimeoutMs: 5000,
    });
    const consumer = q.consume("work", async (job) => {
      if (job.payload && job.payload.fail === true) {
        throw new Error(job.payload.reason || "forced failure");
      }
      ctx.db.exec(
        "INSERT OR REPLACE INTO processed_jobs (id, payload, attempts, processed_at) VALUES (?, ?, ?, ?)",
        [job.id, JSON.stringify(job.payload ?? null), job.attempts, Date.now()],
      );
    });
    state = { q, consumer };
    queues.set(ctx.id, state);
  }
  return state;
}

export default {
  async fetch(req, ctx) {
    const { q } = getQueueState(ctx);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/enqueue") {
      const body = req.json() ?? {};
      const opts = {};
      if (body.delayMs !== undefined) opts.delayMs = Math.max(0, Number(body.delayMs));
      if (body.maxRetries !== undefined) opts.maxRetries = Math.max(0, Math.min(100, Number(body.maxRetries)));
      if (body.priority !== undefined) opts.priority = Math.trunc(Number(body.priority));
      if (typeof body.idempotencyKey === "string" && body.idempotencyKey) {
        opts.idempotencyKey = body.idempotencyKey;
      }
      const id = q.enqueue("work", body.payload ?? {}, opts);
      return Response.json({ id, queued: true }, { status: 201 });
    }

    if (req.method === "GET" && path.startsWith("/jobs/")) {
      const id = Number(path.slice("/jobs/".length));
      if (!Number.isInteger(id) || id <= 0) return Response.json({ error: "invalid id" }, { status: 400 });
      const job = q.get(id);
      if (!job) return Response.json({ error: "not found", id }, { status: 404 });
      return Response.json(job);
    }

    if (req.method === "GET" && path === "/stats") {
      return Response.json({ egg: ctx.id, stats: q.stats("work") });
    }

    if (req.method === "GET" && path === "/dead") {
      const dead = q.deadLetters("work", 100);
      return Response.json({ egg: ctx.id, dead });
    }

    if (req.method === "POST" && path.startsWith("/dead/") && path.endsWith("/retry")) {
      const idStr = path.slice("/dead/".length, -"/retry".length);
      const id = Number(idStr);
      if (!Number.isInteger(id) || id <= 0) return Response.json({ error: "invalid id" }, { status: 400 });
      const ok = q.retryDead(id);
      return Response.json({ ok, id }, { status: ok ? 200 : 404 });
    }

    if (req.method === "GET" && (path === "/processed" || path === "/")) {
      const rows = ctx.db.rows(
        "SELECT id, payload, attempts, processed_at FROM processed_jobs ORDER BY id ASC",
      );
      return Response.json({
        egg: ctx.id,
        processed: rows.map((r) => ({
          id: r.id,
          payload: JSON.parse(r.payload),
          attempts: r.attempts,
          processed_at: r.processed_at,
        })),
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onHibernate(ctx) {
    const state = queues.get(ctx.id);
    if (state) {
      try { state.consumer.stop(); } catch {}
      try { state.q.close(); } catch {}
      queues.delete(ctx.id);
    }
  },
};
