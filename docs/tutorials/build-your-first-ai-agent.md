---
title: Build Your First AI Agent
description: Write, run, chat with, and schedule wake-ups for a stateful AI agent Egg.
type: tutorial
audience: beginners
---

# Build Your First AI Agent

In this tutorial you will write a stateful AI agent as a single `eggs` module, run it, chat with it, and schedule a follow-up wake-up. The agent keeps its conversation history in its own SQLite database and survives hibernation.

**Prerequisites:** complete [Getting Started](getting-started.md), and have an OpenAI-compatible API key available for the `curl` requests below. If you want to skip the outbound LLM call, the state and alarm steps work without it.

## 1. Write the Agent (`agent.js`)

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

## 2. Run the Agent

Start `eggs` with outbound access to the LLM API and a short idle timeout so you can watch hibernation:

```sh
eggs \
  --entry agent.js \
  --port 8787 \
  --allow-net api.openai.com:443 \
  --idle-ms 5000
```

**Success check:** the startup card lists `default → agent.js` and the process stays up.

## 3. Chat and Verify Persistence

In another terminal, chat with agent `user-42`:

```sh
curl -s -X POST -H "Content-Type: application/json" \
  -H "X-LLM-Token: $OPENAI_API_KEY" \
  http://127.0.0.1:8787/eggs/user-42/chat \
  -d '{"prompt":"Summarize my last 3 tasks"}'
```

Then read the agent's history:

```sh
curl -s http://127.0.0.1:8787/eggs/user-42/
```

**Success check:** the response contains the `messages` rows for `user-42`. A second agent ID such as `user-43` starts with an empty history — each agent has its own database.

## 4. Schedule a Follow-Up Wake-Up

Ask the agent to schedule an autonomous wake-up five minutes from now:

```sh
curl -s -X POST -H "Content-Type: application/json" \
  http://127.0.0.1:8787/eggs/user-42/schedule \
  -d '{"delay_ms":300000}'
```

**Success check:** the response contains `fireAt` (epoch milliseconds). `eggs` writes `<egg_dir>/alarm.txt`, and the agent can wake and hibernate without losing its state.

## Next steps

- [Build Multi-Agent Apps](../how-to/build-multi-agent-apps.md) — register specialist agents and coordinate them.
- [Schedule Alarms](../how-to/schedule-alarms.md) — handle alarms, cancel them, and use the control API.
- [AI Agent Architecture](../explanation/ai-agent-architecture.md) — why `eggs` fits multi-agent systems.
- [Configure Permissions and Sandboxing](../how-to/configure-permissions.md) — scope outbound network access safely.
