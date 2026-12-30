// runtime/egg_pool_worker.js
// Multiplexed Fairyfly worker for `--isolation=pool` mode.
// Isolates each Egg's SQLite database and ctx inside a bounded LRU context map.

const eggPort = Number(process.env.EGG_PORT);
const eggEntry = process.env.EGG_ENTRY;
const internalToken = process.env.EGG_INTERNAL_TOKEN;
const MAX_CONTEXTS = 64;

if (!eggPort || !eggEntry || !internalToken) {
  console.error("egg_pool_worker: missing EGG_PORT, EGG_ENTRY, or EGG_INTERNAL_TOKEN");
  process.exit(1);
}

const imported = await import(eggEntry);
const mod = imported.default ?? imported;
if (typeof mod.fetch !== "function") {
  console.error(`egg_pool_worker: module '${eggEntry}' must export default { fetch(req, ctx) }`);
  process.exit(1);
}

const contexts = new Map();

function getHeader(headers, name) {
  if (!headers) return null;
  if (typeof headers.get === "function") return headers.get(name);
  const lower = name.toLowerCase();
  for (const k of Object.keys(headers)) {
    if (k.toLowerCase() === lower) return headers[k];
  }
  return null;
}

function constantTimeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function isInternalAuthorized(headers) {
  return constantTimeEqual(getHeader(headers, "x-eggs-internal-token"), internalToken);
}

function parseQueryId(url) {
  const q = url.indexOf("?");
  if (q < 0) return null;
  for (const part of url.slice(q + 1).split("&")) {
    if (part.startsWith("id=")) return part.slice(3);
  }
  return null;
}

function closeContext(id, entry) {
  try {
    entry.db.execNoArgs("PRAGMA wal_checkpoint(TRUNCATE)");
    entry.db.close();
  } catch {}
  contexts.delete(id);
}

function getOrOpenContext(id, eggDir) {
  const existing = contexts.get(id);
  if (existing) {
    contexts.delete(id);
    contexts.set(id, existing);
    return existing;
  }
  if (contexts.size >= MAX_CONTEXTS) {
    const oldestKey = contexts.keys().next().value;
    if (oldestKey !== undefined) {
      closeContext(oldestKey, contexts.get(oldestKey));
    }
  }
  const dbPath = `${eggDir}/egg.db`;
  const db = Database.open(dbPath);
  db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
  const alarmFile = `${eggDir}/alarm.txt`;
  const ctx = {
    id,
    db,
    dir: eggDir,
    setAlarm(delayMs) {
      const fireAt = Date.now() + Math.max(0, Math.floor(Number(delayMs) || 0));
      fs.writeFile(alarmFile, `${fireAt}\n`);
      return fireAt;
    },
    cancelAlarm() {
      if (fs.exists(alarmFile)) fs.rm(alarmFile);
    },
    backup() {
      db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
      return true;
    },
    serialize() {
      db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
      return fs.readFile(dbPath);
    },
  };
  const entry = { ctx, db, eggDir };
  contexts.set(id, entry);
  return entry;
}

http.serve({ hostname: "127.0.0.1", port: eggPort }, async (url, method, body, headers) => {
  const path = url.split("?")[0];

  if (path === "/__eggs/health" && method === "GET") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    return new Response(`ok:${internalToken}`, { status: 200 });
  }

  if (path === "/__eggs/hibernate" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    const id = parseQueryId(url) || getHeader(headers, "x-egg-id");
    if (id && contexts.has(id)) {
      const entry = contexts.get(id);
      if (typeof mod.onHibernate === "function") {
        try { await mod.onHibernate(entry.ctx); } catch {}
      }
      closeContext(id, entry);
    }
    return new Response("hibernating", { status: 200 });
  }

  if (path === "/__eggs/checkpoint" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    const id = parseQueryId(url) || getHeader(headers, "x-egg-id");
    if (id && contexts.has(id)) {
      contexts.get(id).db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
    }
    return new Response("checkpoint_ok", { status: 200 });
  }

  if (path === "/__eggs/alarm" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    const id = parseQueryId(url) || getHeader(headers, "x-egg-id");
    const eggDir = getHeader(headers, "x-egg-dir");
    if (!id || (!contexts.has(id) && !eggDir)) return new Response("missing_id", { status: 400 });
    const entry = contexts.has(id) ? contexts.get(id) : getOrOpenContext(id, eggDir);
    if (typeof mod.onAlarm === "function") await mod.onAlarm(entry.ctx);
    return new Response("alarm_ok", { status: 200 });
  }

  const eggId = getHeader(headers, "x-egg-id");
  const eggDir = getHeader(headers, "x-egg-dir");
  if (!eggId || (!contexts.has(eggId) && !eggDir)) {
    return new Response("missing X-Egg-Id or X-Egg-Dir", { status: 400 });
  }
  const entry = contexts.has(eggId) ? contexts.get(eggId) : getOrOpenContext(eggId, eggDir);
  const req = {
    url,
    method,
    body,
    headers,
    text() { return body ?? ""; },
    json() { return body ? JSON.parse(body) : null; },
  };
  return await mod.fetch(req, entry.ctx);
});
