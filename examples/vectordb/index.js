// examples/vectordb/index.js
// Per-Egg nearest-color & vector similarity search stored in SQLite.

const initializedDbs = new WeakSet();

const SEED_COLORS = [
  { id: "red", label: "Red", vec: [255, 0, 0] },
  { id: "crimson", label: "Crimson", vec: [220, 20, 60] },
  { id: "orange", label: "Orange", vec: [255, 165, 0] },
  { id: "yellow", label: "Yellow", vec: [255, 255, 0] },
  { id: "green", label: "Green", vec: [0, 128, 0] },
  { id: "lime", label: "Lime", vec: [0, 255, 0] },
  { id: "teal", label: "Teal", vec: [0, 128, 128] },
  { id: "cyan", label: "Cyan", vec: [0, 255, 255] },
  { id: "blue", label: "Blue", vec: [0, 0, 255] },
  { id: "indigo", label: "Indigo", vec: [75, 0, 130] },
  { id: "purple", label: "Purple", vec: [128, 0, 128] },
  { id: "white", label: "White", vec: [255, 255, 255] },
];

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS vectors (
      id TEXT PRIMARY KEY,
      label TEXT NOT NULL,
      vec TEXT NOT NULL
    )
  `);
  const row = db.row("SELECT COUNT(*) AS n FROM vectors");
  if (!row || row.n === 0) {
    for (const item of SEED_COLORS) {
      db.exec(
        "INSERT OR IGNORE INTO vectors (id, label, vec) VALUES (?, ?, ?)",
        [item.id, item.label, JSON.stringify(item.vec)],
      );
    }
  }
  initializedDbs.add(db);
}

function euclideanDistance(a, b) {
  let sum = 0;
  for (let i = 0; i < a.length; i++) {
    const d = a[i] - b[i];
    sum += d * d;
  }
  return Math.sqrt(sum);
}

function cosineDistance(a, b) {
  let dot = 0;
  let na = 0;
  let nb = 0;
  for (let i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  const denom = Math.sqrt(na) * Math.sqrt(nb);
  if (denom === 0) return 1;
  return 1 - dot / denom;
}

function isNumberVector(v) {
  return Array.isArray(v) && v.length > 0 && v.length <= 256 && v.every((x) => typeof x === "number" && Number.isFinite(x));
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/upsert") {
      const body = req.json() ?? {};
      if (typeof body.id !== "string" || !body.id || !isNumberVector(body.vec)) {
        return Response.json({ error: "requires id and numeric vec[]" }, { status: 400 });
      }
      const label = typeof body.label === "string" && body.label ? body.label : body.id;
      ctx.db.exec(
        "INSERT INTO vectors (id, label, vec) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET label = excluded.label, vec = excluded.vec",
        [body.id, label, JSON.stringify(body.vec)],
      );
      return Response.json({ ok: true, id: body.id, label, dim: body.vec.length });
    }

    if (req.method === "POST" && path === "/search") {
      const body = req.json() ?? {};
      if (!isNumberVector(body.vec)) {
        return Response.json({ error: "requires numeric vec[]" }, { status: 400 });
      }
      const k = Math.max(1, Math.min(50, Math.floor(Number(body.k) || 3)));
      const metric = body.metric === "cosine" ? "cosine" : "euclidean";
      const rows = ctx.db.rows("SELECT id, label, vec FROM vectors");
      const scored = [];
      for (const row of rows) {
        const vec = JSON.parse(row.vec);
        if (vec.length !== body.vec.length) continue;
        const distance = metric === "cosine"
          ? cosineDistance(body.vec, vec)
          : euclideanDistance(body.vec, vec);
        scored.push({ id: row.id, label: row.label, vec, distance });
      }
      scored.sort((a, b) => a.distance - b.distance);
      return Response.json({
        egg: ctx.id,
        metric,
        matches: scored.slice(0, k),
      });
    }

    if (req.method === "GET" && (path === "/list" || path === "/")) {
      const rows = ctx.db.rows("SELECT id, label, vec FROM vectors ORDER BY id ASC");
      return Response.json({
        egg: ctx.id,
        count: rows.length,
        vectors: rows.map((r) => ({ id: r.id, label: r.label, vec: JSON.parse(r.vec) })),
      });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
