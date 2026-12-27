// examples/schema-api/index.js
// Validated REST API using Fairyfly's native Schema validator and SQLite.

const initializedDbs = new WeakSet();

const OrderSchema = new Schema({
  type: "object",
  additionalProperties: false,
  properties: {
    customerEmail: { type: "string", format: "email" },
    item: { type: "string", minLength: 1, maxLength: 100 },
    qty: { type: "integer", min: 1, max: 1000 },
    priority: { type: "string", enum: ["standard", "express"] },
    notes: { type: "string", optional: true },
  },
});

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS orders (
      id TEXT PRIMARY KEY,
      customer_email TEXT NOT NULL,
      item TEXT NOT NULL,
      qty INTEGER NOT NULL,
      priority TEXT NOT NULL,
      notes TEXT,
      created_at INTEGER NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function rowToOrder(row) {
  return {
    id: row.id,
    customerEmail: row.customer_email,
    item: row.item,
    qty: row.qty,
    priority: row.priority,
    notes: row.notes,
    createdAt: row.created_at,
  };
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/orders") {
      let raw;
      try {
        raw = req.json();
      } catch {
        return Response.json({ ok: false, errors: [{ path: "", message: "invalid JSON" }] }, { status: 400 });
      }
      const check = OrderSchema.safeParse(raw);
      if (!check.ok) {
        return Response.json({ ok: false, errors: check.errors }, { status: 400 });
      }
      const data = check.data;
      const id = crypto.randomUUID();
      const createdAt = Date.now();
      const notes = data.notes ?? null;
      ctx.db.exec(
        "INSERT INTO orders (id, customer_email, item, qty, priority, notes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [id, data.customerEmail, data.item, data.qty, data.priority, notes, createdAt],
      );
      return Response.json({
        ok: true,
        order: { id, customerEmail: data.customerEmail, item: data.item, qty: data.qty, priority: data.priority, notes, createdAt },
      }, { status: 201 });
    }

    if (req.method === "GET" && (path === "/orders" || path === "/")) {
      const rows = ctx.db.rows(
        "SELECT id, customer_email, item, qty, priority, notes, created_at FROM orders ORDER BY created_at DESC LIMIT 100",
      );
      return Response.json({ egg: ctx.id, orders: rows.map(rowToOrder) });
    }

    if (req.method === "GET" && path.startsWith("/orders/")) {
      const id = decodeURIComponent(path.slice("/orders/".length));
      const row = ctx.db.row(
        "SELECT id, customer_email, item, qty, priority, notes, created_at FROM orders WHERE id = ?",
        [id],
      );
      if (!row) return Response.json({ error: "order not found", id }, { status: 404 });
      return Response.json({ ok: true, order: rowToOrder(row) });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
