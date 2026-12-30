// examples/pi/index.js
// Stateful AI agent loop Egg with SQLite memory, safe tools, and optional OpenAI-compatible LLM.

const initializedDbs = new WeakSet();
const MAX_TOOL_STEPS = 4;

function ensureSchema(db) {
  if (initializedDbs.has(db)) return;
  db.execNoArgs(`
    BEGIN;
    CREATE TABLE IF NOT EXISTS messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      role TEXT NOT NULL,
      content TEXT NOT NULL,
      tool_name TEXT,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS notes (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      text TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS agent_config (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      endpoint TEXT NOT NULL,
      api_key TEXT NOT NULL,
      model TEXT NOT NULL
    );
    COMMIT;
  `);
  initializedDbs.add(db);
}

// Safe recursive-descent arithmetic parser (+, -, *, /, parentheses, unary minus).
function safeCalc(expr) {
  const src = String(expr).replace(/\s+/g, "");
  if (!src || /[^0-9+\-*/().]/.test(src)) {
    throw new Error("unsupported characters in expression");
  }
  let pos = 0;

  function parseExpression() {
    let left = parseTerm();
    while (pos < src.length && (src[pos] === "+" || src[pos] === "-")) {
      const op = src[pos++];
      const right = parseTerm();
      left = op === "+" ? left + right : left - right;
    }
    return left;
  }

  function parseTerm() {
    let left = parseFactor();
    while (pos < src.length && (src[pos] === "*" || src[pos] === "/")) {
      const op = src[pos++];
      const right = parseFactor();
      if (op === "/" && right === 0) throw new Error("division by zero");
      left = op === "*" ? left * right : left / right;
    }
    return left;
  }

  function parseFactor() {
    if (src[pos] === "+") {
      pos++;
      return parseFactor();
    }
    if (src[pos] === "-") {
      pos++;
      return -parseFactor();
    }
    if (src[pos] === "(") {
      pos++;
      const val = parseExpression();
      if (src[pos] !== ")") throw new Error("unmatched parenthesis");
      pos++;
      return val;
    }
    const start = pos;
    let dotSeen = false;
    while (pos < src.length && ((src[pos] >= "0" && src[pos] <= "9") || src[pos] === ".")) {
      if (src[pos] === ".") {
        if (dotSeen) throw new Error("invalid number");
        dotSeen = true;
      }
      pos++;
    }
    if (pos === start) throw new Error("expected number");
    const num = Number(src.slice(start, pos));
    if (!Number.isFinite(num)) throw new Error("non-finite number");
    return num;
  }

  const result = parseExpression();
  if (pos !== src.length) throw new Error("unexpected trailing token");
  return result;
}

function runTool(ctx, name, args) {
  if (name === "calc") {
    const value = safeCalc(args.expression ?? "");
    return { expression: args.expression, value };
  }
  if (name === "save_note") {
    const text = String(args.text ?? "").trim();
    if (!text) return { error: "empty note" };
    const now = Date.now();
    ctx.db.exec("INSERT INTO notes (text, created_at) VALUES (?, ?)", [text, now]);
    const row = ctx.db.row("SELECT last_insert_rowid() AS id");
    return { saved: true, id: row.id, text };
  }
  if (name === "list_notes") {
    const notes = ctx.db.rows("SELECT id, text, created_at FROM notes ORDER BY id ASC");
    return { count: notes.length, notes };
  }
  if (name === "schedule_followup") {
    const delayMs = Math.max(50, Math.min(86_400_000, Math.floor(Number(args.delayMs) || 500)));
    const fireAt = ctx.setAlarm(delayMs);
    return { scheduled: true, delayMs, fireAt };
  }
  return { error: `unknown tool: ${name}` };
}

function localPlan(userMessage) {
  const trimmed = userMessage.trim();
  const lower = trimmed.toLowerCase();

  const noteMatch = trimmed.match(/^(?:save\s+note|note|remember)\s*:?\s+(.+)$/i);
  if (noteMatch) {
    return { tool: "save_note", args: { text: noteMatch[1].trim() } };
  }

  if (lower.includes("list notes") || lower.includes("show notes") || lower === "notes") {
    return { tool: "list_notes", args: {} };
  }

  const calcMatch = trimmed.match(/(?:calc(?:ulate)?|compute|eval)\s*:?\s*([0-9+\-*/().\s]+)/i);
  if (calcMatch) {
    return { tool: "calc", args: { expression: calcMatch[1].trim() } };
  }
  if (/^[0-9+\-*/().\s]+$/.test(trimmed) && /[+\-*/]/.test(trimmed)) {
    return { tool: "calc", args: { expression: trimmed } };
  }

  const remindMatch = trimmed.match(/(?:remind|follow\s*up)\s+(?:in\s+)?(\d+)\s*ms/i);
  if (remindMatch) {
    return { tool: "schedule_followup", args: { delayMs: Number(remindMatch[1]) } };
  }

  return {
    reply: `Echo from agent ${trimmed ? `"${trimmed}"` : "(empty)"}. Try: "calc 6 * 7", "save note buy milk", "list notes", or "remind in 200ms".`,
  };
}

async function callRemoteLlm(cfg, messages) {
  const res = await fetch(cfg.endpoint, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${cfg.api_key}`,
    },
    body: JSON.stringify({
      model: cfg.model,
      messages: messages.map((m) => ({ role: m.role, content: m.content })),
    }),
  });
  if (!res.ok) throw new Error(`LLM HTTP ${res.status}`);
  const data = await res.json();
  const content = data?.choices?.[0]?.message?.content;
  if (typeof content !== "string") throw new Error("unexpected LLM response shape");
  return content;
}

export default {
  async fetch(req, ctx) {
    ensureSchema(ctx.db);
    const parsed = new URL(req.url, "http://egg.local");
    const path = parsed.pathname;

    if (req.method === "POST" && path === "/config") {
      const body = req.json() ?? {};
      const endpoint = typeof body.endpoint === "string" ? body.endpoint.trim() : "";
      const apiKey = typeof body.apiKey === "string" ? body.apiKey.trim() : "";
      const model = typeof body.model === "string" && body.model.trim() ? body.model.trim() : "gpt-4o-mini";
      if (!endpoint || !apiKey) {
        return Response.json({ error: "endpoint and apiKey are required" }, { status: 400 });
      }
      ctx.db.exec(
        `INSERT INTO agent_config (id, endpoint, api_key, model) VALUES (1, ?, ?, ?)
         ON CONFLICT(id) DO UPDATE SET endpoint = excluded.endpoint, api_key = excluded.api_key, model = excluded.model`,
        [endpoint, apiKey, model],
      );
      return Response.json({ ok: true, endpoint, model });
    }

    if (req.method === "POST" && path === "/chat") {
      const body = req.json() ?? {};
      const message = typeof body.message === "string" ? body.message.trim() : "";
      if (!message) return Response.json({ error: "message is required" }, { status: 400 });

      ctx.db.exec(
        "INSERT INTO messages (role, content, tool_name, created_at) VALUES ('user', ?, NULL, ?)",
        [message, Date.now()],
      );

      const llmCfg = ctx.db.row("SELECT endpoint, api_key, model FROM agent_config WHERE id = 1");
      const toolCalls = [];
      let reply = "";

      if (llmCfg) {
        const recent = ctx.db.rows("SELECT role, content FROM messages ORDER BY id ASC");
        reply = await callRemoteLlm(llmCfg, recent);
      } else {
        for (let step = 0; step < MAX_TOOL_STEPS; step++) {
          const plan = localPlan(message);
          if (!plan.tool) {
            reply = plan.reply;
            break;
          }
          const result = runTool(ctx, plan.tool, plan.args);
          toolCalls.push({ tool: plan.tool, args: plan.args, result });
          ctx.db.exec(
            "INSERT INTO messages (role, content, tool_name, created_at) VALUES ('tool', ?, ?, ?)",
            [JSON.stringify(result), plan.tool, Date.now()],
          );
          if (plan.tool === "calc") {
            reply = `${plan.args.expression} = ${result.value}`;
          } else if (plan.tool === "save_note") {
            reply = `Saved note #${result.id}: ${result.text}`;
          } else if (plan.tool === "list_notes") {
            reply = `You have ${result.count} note(s).`;
          } else if (plan.tool === "schedule_followup") {
            reply = `Follow-up scheduled in ${result.delayMs}ms.`;
          }
          break;
        }
      }

      ctx.db.exec(
        "INSERT INTO messages (role, content, tool_name, created_at) VALUES ('assistant', ?, NULL, ?)",
        [reply, Date.now()],
      );
      return Response.json({ egg: ctx.id, reply, toolCalls });
    }

    if (req.method === "GET" && path === "/history") {
      const messages = ctx.db.rows(
        "SELECT id, role, content, tool_name, created_at FROM messages ORDER BY id ASC",
      );
      return Response.json({ egg: ctx.id, messages });
    }

    if (req.method === "GET" && path === "/notes") {
      const notes = ctx.db.rows("SELECT id, text, created_at FROM notes ORDER BY id ASC");
      return Response.json({ egg: ctx.id, notes });
    }

    if (req.method === "POST" && path === "/reset") {
      ctx.db.execNoArgs("DELETE FROM messages; DELETE FROM notes;");
      return Response.json({ ok: true, reset: true });
    }

    return Response.json({ error: "not found", path }, { status: 404 });
  },

  async onAlarm(ctx) {
    ensureSchema(ctx.db);
    ctx.db.exec(
      "INSERT INTO messages (role, content, tool_name, created_at) VALUES ('assistant', ?, 'schedule_followup', ?)",
      ["Autonomous follow-up triggered by durable alarm.", Date.now()],
    );
  },
};
