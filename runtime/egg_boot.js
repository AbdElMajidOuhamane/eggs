// runtime/egg_boot.js
// Fairyfly bootstrapper for an isolated Egg process.
// Supports HTTP, WebSockets, SQLite, durable alarms, standby zygote activation, and clean hibernation.

const isStandby = process.env.EGG_STANDBY === "1";
let eggId = process.env.EGG_ID || "";
const eggPort = Number(process.env.EGG_PORT);
let eggDbPath = process.env.EGG_DB || "";
const eggEntry = process.env.EGG_ENTRY;
let eggDir = process.env.EGG_DIR || "";
const internalToken = process.env.EGG_INTERNAL_TOKEN;

if (!eggPort || !eggEntry || !internalToken || (!isStandby && (!eggId || !eggDbPath || !eggDir))) {
  console.error("egg_boot: missing required EGG_* environment variables");
  process.exit(1);
}

let db = null;
let alarmFile = "";

function openEggStorage(id, dbPath, dir) {
  eggId = id;
  eggDbPath = dbPath;
  eggDir = dir;
  alarmFile = `${eggDir}/alarm.txt`;
  db = Database.open(eggDbPath);
  db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
}

if (!isStandby) {
  openEggStorage(eggId, eggDbPath, eggDir);
}

const imported = await import(eggEntry);
const mod = imported.default ?? imported;

if (typeof mod.fetch !== "function") {
  console.error(`egg_boot: module '${eggEntry}' must export a default { fetch(req, ctx) }`);
  if (db) db.close();
  process.exit(1);
}

const ctx = {
  get id() {
    return eggId;
  },
  get db() {
    return db;
  },
  get dir() {
    return eggDir;
  },
  setAlarm(delayMs) {
    const fireAt = Date.now() + Math.max(0, Math.floor(Number(delayMs) || 0));
    fs.writeFile(alarmFile, `${fireAt}\n`);
    return fireAt;
  },
  cancelAlarm() {
    if (alarmFile && fs.exists(alarmFile)) {
      fs.rm(alarmFile);
    }
  },
  backup() {
    if (!db) return false;
    db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
    return true;
  },
  serialize() {
    if (!db || !eggDbPath) return null;
    db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
    return fs.readFile(eggDbPath);
  },
};

let hibernating = false;

const serveOpts = {
  hostname: "127.0.0.1",
  port: eggPort,
};

if (mod.websocket) {
  serveOpts.websocket = typeof mod.websocket === "function" ? mod.websocket(ctx) : mod.websocket;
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
  if (!headers) return false;
  const tok = typeof headers.get === "function"
    ? headers.get("x-eggs-internal-token")
    : (headers["x-eggs-internal-token"] ?? headers["X-Eggs-Internal-Token"]);
  return constantTimeEqual(tok, internalToken);
}

if (isStandby && process.env.FF_READY_FD) {
  try {
    fs.writeFile(`/dev/fd/${process.env.FF_READY_FD}`, "ready\n");
  } catch {}
}

http.serve(serveOpts, async (url, method, body, headers) => {
  if (url === "/__eggs/health" && method === "GET") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    return new Response(`ok:${internalToken}`, { status: 200 });
  }

  if (url === "/__eggs/activate" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    if (db) return new Response("already_active", { status: 409 });
    try {
      const cfg = JSON.parse(body || "{}");
      if (
        typeof cfg.id !== "string" ||
        !/^[A-Za-z0-9_-]{1,64}$/.test(cfg.id) ||
        typeof cfg.dir !== "string" ||
        typeof cfg.db !== "string" ||
        cfg.dir.length === 0 ||
        cfg.dir.includes("..") ||
        cfg.db.includes("..") ||
        cfg.db !== `${cfg.dir}/egg.db`
      ) {
        return new Response("bad_activate", { status: 400 });
      }
      openEggStorage(cfg.id, cfg.db, cfg.dir);
      return new Response("activated", { status: 200 });
    } catch (err) {
      console.error("egg_boot: activate error:", err?.message ?? err);
      return new Response("activate_error", { status: 500 });
    }
  }

  if (url === "/__eggs/checkpoint" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    try {
      if (db) db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
      return new Response("checkpoint_ok", { status: 200 });
    } catch (err) {
      console.error("egg_boot: checkpoint error:", err?.message ?? err);
      return new Response("checkpoint_error", { status: 500 });
    }
  }

  if (url === "/__eggs/alarm" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    try {
      if (typeof mod.onAlarm === "function") {
        await mod.onAlarm(ctx);
      }
      return new Response("alarm_ok", { status: 200 });
    } catch (err) {
      console.error("egg_boot: alarm error:", err?.message ?? err);
      return new Response("alarm_error", { status: 500 });
    }
  }

  if (url === "/__eggs/hibernate" && method === "POST") {
    if (!isInternalAuthorized(headers)) return new Response("forbidden", { status: 403 });
    if (!hibernating) {
      hibernating = true;
      try {
        if (typeof mod.onHibernate === "function") {
          await mod.onHibernate(ctx);
        }
        if (db) {
          db.execNoArgs("PRAGMA wal_checkpoint(TRUNCATE)");
          db.close();
        }
      } catch (err) {
        console.error("egg_boot: hibernate error:", err?.message ?? err);
      }
      setTimeout(() => process.exit(0), 5);
    }
    return new Response("hibernating", { status: 200 });
  }

  if (!db) return new Response("not_activated", { status: 503 });

  const req = {
    url,
    method,
    body,
    headers,
    text() {
      return body ?? "";
    },
    json() {
      return body ? JSON.parse(body) : null;
    },
  };

  return await mod.fetch(req, ctx);
});
