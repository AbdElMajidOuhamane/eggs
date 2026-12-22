// runtime/egg_boot.js
// Fairyfly bootstrapper for an isolated Egg process.
// Supports HTTP, WebSockets, SQLite, durable alarms, and clean hibernation.

const eggId = process.env.EGG_ID;
const eggPort = Number(process.env.EGG_PORT);
const eggDbPath = process.env.EGG_DB;
const eggEntry = process.env.EGG_ENTRY;
const eggDir = process.env.EGG_DIR;

if (!eggId || !eggPort || !eggDbPath || !eggEntry || !eggDir) {
  console.error("egg_boot: missing EGG_ID, EGG_PORT, EGG_DB, EGG_ENTRY, or EGG_DIR");
  process.exit(1);
}

const db = Database.open(eggDbPath);
db.execNoArgs("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;");
const imported = await import(eggEntry);
const mod = imported.default ?? imported;

if (typeof mod.fetch !== "function") {
  console.error(`egg_boot: module '${eggEntry}' must export a default { fetch(req, ctx) }`);
  db.close();
  process.exit(1);
}

const alarmFile = `${eggDir}/alarm.txt`;

const ctx = {
  id: eggId,
  db,
  setAlarm(delayMs) {
    const fireAt = Date.now() + Math.max(0, Math.floor(Number(delayMs) || 0));
    fs.writeFile(alarmFile, `${fireAt}\n`);
    return fireAt;
  },
  cancelAlarm() {
    if (fs.exists(alarmFile)) {
      fs.rm(alarmFile);
    }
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

http.serve(serveOpts, async (url, method, body, headers) => {
  if (url === "/__eggs/health" && method === "GET") {
    return new Response("ok", { status: 200 });
  }

  if (url === "/__eggs/checkpoint" && method === "POST") {
    try {
      db.execNoArgs("PRAGMA wal_checkpoint(PASSIVE)");
      return new Response("checkpoint_ok", { status: 200 });
    } catch (err) {
      console.error("egg_boot: checkpoint error:", err?.message ?? err);
      return new Response("checkpoint_error", { status: 500 });
    }
  }

  if (url === "/__eggs/alarm" && method === "POST") {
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
    if (!hibernating) {
      hibernating = true;
      try {
        if (typeof mod.onHibernate === "function") {
          await mod.onHibernate(ctx);
        }
        db.execNoArgs("PRAGMA wal_checkpoint(TRUNCATE)");
        db.close();
      } catch (err) {
        console.error("egg_boot: hibernate error:", err?.message ?? err);
      }
      setTimeout(() => process.exit(0), 5);
    }
    return new Response("hibernating", { status: 200 });
  }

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
