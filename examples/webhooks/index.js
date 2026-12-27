// examples/webhooks/index.js
// Reliable outbound webhook dispatcher with HMAC-SHA256 signing, retry(), and CircuitBreaker.

const initializedDbs = new WeakSet();
const breakers = new Map();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS subscriptions (
      id TEXT PRIMARY KEY,
      url TEXT NOT NULL,
      secret TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS deliveries (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      subscription_id TEXT NOT NULL,
      event TEXT NOT NULL,
      status INTEGER,
      attempts INTEGER NOT NULL,
      ok INTEGER NOT NULL,
      signature TEXT NOT NULL,
      error TEXT,
      created_at INTEGER NOT NULL
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

function getBreaker(eggId) {
  let cb = breakers.get(eggId);
  if (!cb) {
    cb = new CircuitBreaker({
      failureThreshold: 3,
      successThreshold: 1,
      resetTimeoutMs: 5000,
      halfOpenMaxCalls: 1,
    });
    breakers.set(eggId, cb);
  }
  return cb;
}

function toHex(buf) {
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function signPayload(secret, bodyText) {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(bodyText));
  return `sha256=${toHex(sig)}`;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const cb = getBreaker(ctx.id);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/subscriptions") {
      const body = req.json() ?? {};
      const id = typeof body.id === "string" && body.id.trim() ? body.id.trim() : crypto.randomUUID();
      const url = typeof body.url === "string" ? body.url.trim() : "";
      const secret = typeof body.secret === "string" ? body.secret : "";
      if (!url || !secret) {
        return Response.json({ error: "url and secret are required" }, { status: 400 });
      }
      ctx.db.exec(
        "INSERT INTO subscriptions (id, url, secret, created_at) VALUES (?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET url = excluded.url, secret = excluded.secret",
        [id, url, secret, Date.now()],
      );
      return Response.json({ ok: true, id, url }, { status: 201 });
    }

    if (req.method === "POST" && path === "/dispatch") {
      const body = req.json() ?? {};
      const subscriptionId = typeof body.subscriptionId === "string" ? body.subscriptionId.trim() : "";
      const event = typeof body.event === "string" && body.event.trim() ? body.event.trim() : "webhook.event";
      const sub = ctx.db.row(
        "SELECT id, url, secret FROM subscriptions WHERE id = ?",
        [subscriptionId],
      );
      if (!sub) return Response.json({ error: "subscription not found" }, { status: 404 });

      const wireBody = JSON.stringify({
        event,
        payload: body.payload ?? null,
        sentAt: Date.now(),
      });
      const signature = await signPayload(sub.secret, wireBody);
      let attempts = 0;
      let lastStatus = 0;

      try {
        const result = await cb.exec(() =>
          retry(
            async () => {
              attempts += 1;
              const res = await fetch(sub.url, {
                method: "POST",
                headers: {
                  "content-type": "application/json",
                  "x-webhook-event": event,
                  "x-webhook-signature": signature,
                },
                body: wireBody,
              });
              lastStatus = res.status;
              if (!res.ok) throw new Error(`HTTP ${res.status}`);
              return { status: res.status, body: await res.text() };
            },
            { retries: 2, baseDelayMs: 30, maxDelayMs: 100, jitter: false },
          ),
        );
        ctx.db.exec(
          "INSERT INTO deliveries (subscription_id, event, status, attempts, ok, signature, error, created_at) VALUES (?, ?, ?, ?, 1, ?, NULL, ?)",
          [sub.id, event, result.status, attempts, signature, Date.now()],
        );
        return Response.json({ ok: true, attempts, status: result.status, signature, response: result.body });
      } catch (err) {
        const errMsg = String(err?.message ?? err);
        ctx.db.exec(
          "INSERT INTO deliveries (subscription_id, event, status, attempts, ok, signature, error, created_at) VALUES (?, ?, ?, ?, 0, ?, ?, ?)",
          [sub.id, event, lastStatus || null, attempts, signature, errMsg, Date.now()],
        );
        return Response.json({ ok: false, attempts, status: lastStatus, signature, error: errMsg }, { status: 502 });
      }
    }

    if (req.method === "GET" && path === "/deliveries") {
      const deliveries = ctx.db.rows(
        "SELECT id, subscription_id, event, status, attempts, ok, signature, error, created_at FROM deliveries ORDER BY id DESC LIMIT 50",
      );
      return Response.json({ egg: ctx.id, deliveries });
    }

    if (req.method === "GET" && (path === "/breaker" || path === "/")) {
      return Response.json({ egg: ctx.id, breaker: cb.stats() });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onHibernate(ctx) {
    breakers.delete(ctx.id);
  },
};
