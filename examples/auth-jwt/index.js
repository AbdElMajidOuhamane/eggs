// examples/auth-jwt/index.js
// Auth & session Egg using bcrypt, HS256 JWT, cookies, and SQLite token revocation.

const initializedDbs = new WeakSet();

function getHeader(headers, name) {
  if (!headers) return null;
  if (typeof headers.get === "function") return headers.get(name);
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return headers[k];
  }
  return null;
}

function toHex(bytes) {
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS auth_meta (
      key TEXT PRIMARY KEY,
      val TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS users (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      email TEXT UNIQUE NOT NULL,
      password_hash TEXT NOT NULL,
      role TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS revoked_tokens (
      jti TEXT PRIMARY KEY,
      revoked_at INTEGER NOT NULL
    );
    COMMIT;
  `);
  const existing = db.row("SELECT val FROM auth_meta WHERE key = 'jwt_secret'");
  if (!existing) {
    const raw = new Uint8Array(32);
    crypto.getRandomValues(raw);
    db.exec("INSERT INTO auth_meta (key, val) VALUES ('jwt_secret', ?)", [toHex(raw)]);
  }
  initializedDbs.add(db);
}

function getSecret(db) {
  return db.row("SELECT val FROM auth_meta WHERE key = 'jwt_secret'").val;
}

function extractToken(headers) {
  const auth = getHeader(headers, "authorization");
  if (auth && auth.toLowerCase().startsWith("bearer ")) {
    const tok = auth.slice(7).trim();
    if (tok) return tok;
  }
  const cookieHeader = getHeader(headers, "cookie");
  if (cookieHeader) {
    const parsed = cookies.parse(cookieHeader);
    if (parsed && parsed.sid) return parsed.sid;
  }
  return null;
}

function verifyRequestToken(db, headers) {
  const token = extractToken(headers);
  if (!token) return { ok: false, status: 401, error: "missing token" };
  let claims;
  try {
    claims = jwt.verify(token, getSecret(db), { alg: "HS256", issuer: "eggs-auth" });
  } catch (err) {
    return { ok: false, status: 401, error: String(err?.message ?? "invalid token") };
  }
  if (!claims.jti) return { ok: false, status: 401, error: "missing jti" };
  const revoked = db.row("SELECT jti FROM revoked_tokens WHERE jti = ?", [claims.jti]);
  if (revoked) return { ok: false, status: 401, error: "token revoked" };
  return { ok: true, claims };
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/register") {
      const body = req.json() ?? {};
      const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
      const password = typeof body.password === "string" ? body.password : "";
      const role = typeof body.role === "string" && body.role.trim() ? body.role.trim() : "user";
      if (!email || !email.includes("@") || password.length < 4) {
        return Response.json({ error: "valid email and password (>= 4 chars) required" }, { status: 400 });
      }
      const existing = ctx.db.row("SELECT id FROM users WHERE email = ?", [email]);
      if (existing) {
        return Response.json({ error: "email already registered" }, { status: 409 });
      }
      const passwordHash = await crypto.bcrypt.hash(password, { cost: 6 });
      ctx.db.exec(
        "INSERT INTO users (email, password_hash, role, created_at) VALUES (?, ?, ?, ?)",
        [email, passwordHash, role, Date.now()],
      );
      const inserted = ctx.db.row("SELECT id FROM users WHERE email = ?", [email]);
      return Response.json({ id: inserted.id, email, role }, { status: 201 });
    }

    if (req.method === "POST" && path === "/login") {
      const body = req.json() ?? {};
      const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
      const password = typeof body.password === "string" ? body.password : "";
      if (!email || !password) {
        return Response.json({ error: "email and password required" }, { status: 400 });
      }
      const user = ctx.db.row(
        "SELECT id, email, password_hash, role FROM users WHERE email = ?",
        [email],
      );
      if (!user) return Response.json({ error: "invalid credentials" }, { status: 401 });
      const valid = await crypto.bcrypt.verify(password, user.password_hash);
      if (!valid) return Response.json({ error: "invalid credentials" }, { status: 401 });

      const jti = crypto.randomUUID();
      const token = jwt.sign(
        { email: user.email, role: user.role },
        getSecret(ctx.db),
        {
          alg: "HS256",
          expiresIn: 3600,
          issuer: "eggs-auth",
          subject: String(user.id),
          jwtid: jti,
        },
      );
      const setCookie = cookies.serialize("sid", token, {
        httpOnly: true,
        sameSite: "lax",
        path: "/",
        maxAge: 3600,
      });
      return new Response(
        JSON.stringify({ token, user: { id: user.id, email: user.email, role: user.role } }),
        {
          status: 200,
          headers: {
            "content-type": "application/json",
            "set-cookie": setCookie,
          },
        },
      );
    }

    if (req.method === "GET" && path === "/me") {
      const auth = verifyRequestToken(ctx.db, req.headers);
      if (!auth.ok) return Response.json({ error: auth.error }, { status: auth.status });
      return Response.json({
        sub: auth.claims.sub,
        email: auth.claims.email,
        role: auth.claims.role,
        jti: auth.claims.jti,
      });
    }

    if (req.method === "POST" && path === "/logout") {
      const auth = verifyRequestToken(ctx.db, req.headers);
      if (!auth.ok) return Response.json({ error: auth.error }, { status: auth.status });
      ctx.db.exec(
        "INSERT OR IGNORE INTO revoked_tokens (jti, revoked_at) VALUES (?, ?)",
        [auth.claims.jti, Date.now()],
      );
      return Response.json({ loggedOut: true });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },
};
