# Building Stateful AI Agents with `eggs`

`eggs` maps naturally to multi-agent AI systems: every agent instance (or user session / task) runs as its own isolated `ff` OS process with a private SQLite database (`ctx.db`), durable wake-up alarms (`ctx.setAlarm` / `onAlarm`), and scale-to-zero hibernation.

---

## Why `eggs` Fits AI Agents

- **1 Agent = 1 Isolated Egg**: Conversation history, tool state, and memory live in `<egg_dir>/egg.db` — zero shared-database contention or cross-agent data leaks.
- **Scale-to-Zero Memory**: Idle agents hibernate (`onHibernate` + `wal_checkpoint(TRUNCATE)`) and drop to **0 MiB RAM**, waking in a few milliseconds on the next message.
- **Autonomous Wake-Ups**: `ctx.setAlarm(delayMs)` schedules retries, follow-ups, or periodic checks even after the agent has hibernated.
- **Kernel Guardrails**: Each agent runs under deny-by-default `--allow-read/write/net/env`, heap/CPU caps, and Linux Landlock + seccomp-bpf (`--simple-sandbox`).

---

## 1. Write an Agent (`agent.js`)

```js
export default {
  async fetch(req, ctx) {
    ctx.db.execNoArgs(`
      BEGIN;
      CREATE TABLE IF NOT EXISTS messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        role TEXT NOT NULL,
        content TEXT NOT NULL
      );
      COMMIT;
    `);

    const path = req.url.split("?")[0];

    if (req.method === "POST" && path === "/chat") {
      const { prompt } = req.json();
      ctx.db.exec(`INSERT INTO messages (role, content) VALUES (?, ?)`, ["user", prompt]);

      const history = ctx.db.rows(`SELECT role, content FROM messages ORDER BY id`);
      const res = await fetch("https://api.openai.com/v1/chat/completions", {
        method: "POST",
        headers: {
          "content-type": "application/json",
          // Note: eggs does not forward host env vars like OPENAI_API_KEY into
          // Egg processes (--allow-env is fixed to EGG_*). Inject credentials
          // via a local proxy/gateway in --allow-net or pass a scoped token per request.
          authorization: `Bearer ${req.headers?.get?.("x-llm-token") ?? req.headers?.["x-llm-token"] ?? ""}`,
        },
        body: JSON.stringify({ model: "gpt-4o-mini", messages: history }),
      });
      const reply = (await res.json()).choices[0].message.content;

      ctx.db.exec(`INSERT INTO messages (role, content) VALUES (?, ?)`, ["assistant", reply]);
      return Response.json({ agent: ctx.id, reply });
    }

    if (req.method === "POST" && path === "/schedule") {
      const { delay_ms } = req.json();
      const fireAt = ctx.setAlarm(delay_ms ?? 60_000);
      return Response.json({ agent: ctx.id, fireAt });
    }

    return Response.json({
      agent: ctx.id,
      messages: ctx.db.rows(`SELECT id, role, content FROM messages ORDER BY id`),
    });
  },

  async onAlarm(ctx) {
    // Runs autonomously when the scheduled alarm fires (even after hibernation)
  },

  async onHibernate(ctx) {
    // Optional cleanup before SQLite WAL checkpoint + process exit
  },
};
```

---

## 2. Run Multi-Role Agents

Register specialist agent bundles with `--app`, allow outbound LLM + agent-to-agent scopes via `--allow-net`, and tune `--idle-ms` for how long warm agents stay resident between turns:

```sh
eggs \
  --host 0.0.0.0 --port 8787 \
  --entry agent.js \
  --app researcher=agents/researcher.js \
  --app coder=agents/coder.js \
  --allow-net api.openai.com:443,127.0.0.1:8787 \
  --idle-ms 120000 \
  --admin-token "$EGGS_ADMIN_TOKEN"
```

---

## 3. Invoke & Coordinate Agents

```sh
# Chat with agent "user-42" (hatches on demand)
curl -s -X POST -H "Content-Type: application/json" \
  -H "X-LLM-Token: $OPENAI_API_KEY" \
  http://127.0.0.1:8787/eggs/user-42/chat \
  -d '{"prompt":"Summarize my last 3 tasks"}'

# Call a specialist "researcher" agent for "task-7"
curl -s -X POST -H "Content-Type: application/json" \
  -H "X-LLM-Token: $OPENAI_API_KEY" \
  http://127.0.0.1:8787/apps/researcher/eggs/task-7/chat \
  -d '{"prompt":"Find Zig 0.17 release notes"}'

# Schedule a follow-up wake-up
curl -s -X POST -H "Content-Type: application/json" \
  http://127.0.0.1:8787/eggs/user-42/schedule \
  -d '{"delay_ms":300000}'
```

Agent-to-agent delegation works over plain `fetch("http://127.0.0.1:8787/apps/coder/eggs/task-7/run")` as long as `127.0.0.1:8787` is included in `--allow-net`.

---

## Production Notes

- **Secrets & environment isolation**: `eggs` intentionally runs every Egg with `--allow-env=EGG_ID,EGG_PORT,EGG_DB,EGG_ENTRY,EGG_DIR` and only passes those variables plus `FF_WATCH_PARENT` and `PATH` into the child process. Arbitrary host environment variables (like `OPENAI_API_KEY`) are **not** forwarded into Eggs. To keep API keys out of agent code, route outbound LLM calls through a local proxy/gateway allowed via `--allow-net` or pass scoped per-request tokens in headers.
- **Idle hibernation vs. slow LLM calls**: Active HTTP `fetch` requests and open WebSockets increment `in_flight`, so an Egg will **not** idle-hibernate while a request is in progress. Tune `--idle-ms` based on how long you want warm agents to stay in memory between turns (trading RAM against a few-millisecond cold hatch).
- **Linux Docker**: Run with `--security-opt seccomp=seccomp-iouring.json` so `io_uring` and `--simple-sandbox` (Landlock + seccomp-bpf) both work cleanly.
- **Multi-node scale**: Enable `--s3-endpoint`, `--s3-bucket`, `--node-id`, and `--advertise-addr` so agent SQLite state syncs to S3/R2 and requests transparently forward to the node holding that agent's lease.
