// examples/r2/index.js
// Object storage client using Fairyfly's built-in SigV4 S3Client (S3 / R2 / MinIO).

const initializedDbs = new WeakSet();

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    CREATE TABLE IF NOT EXISTS s3_config (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      endpoint TEXT NOT NULL,
      region TEXT NOT NULL,
      bucket TEXT NOT NULL,
      access_key_id TEXT NOT NULL,
      secret_access_key TEXT NOT NULL
    )
  `);
  initializedDbs.add(db);
}

function getClient(db) {
  const row = db.row(
    "SELECT endpoint, region, bucket, access_key_id, secret_access_key FROM s3_config WHERE id = 1",
  );
  if (!row) return null;
  return new S3Client({
    endpoint: row.endpoint,
    region: row.region,
    bucket: row.bucket,
    accessKeyId: row.access_key_id,
    secretAccessKey: row.secret_access_key,
  });
}

function safeKey(raw) {
  const key = decodeURIComponent(raw);
  if (!key || key.includes("\0") || key.includes("..") || key.startsWith("/")) return null;
  return key;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/config") {
      const body = req.json() ?? {};
      const endpoint = typeof body.endpoint === "string" ? body.endpoint.trim() : "";
      const region = typeof body.region === "string" && body.region.trim() ? body.region.trim() : "us-east-1";
      const bucket = typeof body.bucket === "string" ? body.bucket.trim() : "";
      const accessKeyId = typeof body.accessKeyId === "string" ? body.accessKeyId.trim() : "";
      const secretAccessKey = typeof body.secretAccessKey === "string" ? body.secretAccessKey.trim() : "";
      if (!endpoint || !bucket || !accessKeyId || !secretAccessKey) {
        return Response.json(
          { error: "endpoint, bucket, accessKeyId, and secretAccessKey are required" },
          { status: 400 },
        );
      }
      ctx.db.exec(
        `INSERT INTO s3_config (id, endpoint, region, bucket, access_key_id, secret_access_key)
         VALUES (1, ?, ?, ?, ?, ?)
         ON CONFLICT(id) DO UPDATE SET
           endpoint = excluded.endpoint,
           region = excluded.region,
           bucket = excluded.bucket,
           access_key_id = excluded.access_key_id,
           secret_access_key = excluded.secret_access_key`,
        [endpoint, region, bucket, accessKeyId, secretAccessKey],
      );
      return Response.json({ ok: true, endpoint, region, bucket });
    }

    const s3 = getClient(ctx.db);
    if (!s3) {
      return Response.json({ error: "S3 not configured; POST /config first" }, { status: 400 });
    }

    if (req.method === "GET" && path === "/presign") {
      const key = safeKey(parsed.searchParams.get("key") || "");
      if (!key) return Response.json({ error: "valid key query param required" }, { status: 400 });
      const method = (parsed.searchParams.get("method") || "GET").toUpperCase();
      const expiresIn = Math.max(1, Math.min(604800, Number(parsed.searchParams.get("expiresIn")) || 300));
      const url = method === "PUT"
        ? s3.presignPut(key, expiresIn)
        : method === "GET"
          ? s3.presignGet(key, expiresIn)
          : s3.presign(method, key, expiresIn);
      return Response.json({ key, method, expiresIn, url });
    }

    if (req.method === "GET" && path === "/objects") {
      const res = await s3.list();
      const text = await res.text();
      return new Response(text, {
        status: res.status,
        headers: { "content-type": res.headers.get("content-type") || "application/xml" },
      });
    }

    if (path.startsWith("/objects/")) {
      const key = safeKey(path.slice("/objects/".length));
      if (!key) return Response.json({ error: "invalid object key" }, { status: 400 });

      if (req.method === "PUT") {
        const res = await s3.put(key, req.text());
        return Response.json({ ok: res.ok, status: res.status, key }, { status: res.ok ? 200 : res.status });
      }

      if (req.method === "GET") {
        const res = await s3.get(key);
        if (!res.ok) return Response.json({ error: "object not found", key, status: res.status }, { status: res.status });
        const text = await res.text();
        return new Response(text, {
          status: res.status,
          headers: { "content-type": res.headers.get("content-type") || "application/octet-stream" },
        });
      }

      if (req.method === "HEAD") {
        const res = await s3.head(key);
        return new Response(null, {
          status: res.status,
          headers: {
            "x-object-key": key,
            "content-length": res.headers.get("content-length") || "0",
          },
        });
      }

      if (req.method === "DELETE") {
        const res = await s3.delete(key);
        return Response.json({ ok: res.ok, status: res.status, key }, { status: res.ok ? 200 : res.status });
      }
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
