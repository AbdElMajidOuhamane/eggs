export const INDEX_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Eggs Kanban</title>
  <style>
    :root {
      --bg: #f6f7fb;
      --surface: #ffffff;
      --surface-alt: #f0f2f7;
      --border: #dfe3ec;
      --text: #182033;
      --muted: #616d84;
      --primary: #2563eb;
      --primary-hover: #1d4ed8;
      --danger: #dc2626;
      --ok: #16a34a;
      --warn: #d97706;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
    }
    header {
      background: var(--surface);
      border-bottom: 1px solid var(--border);
      padding: 14px 20px;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 10px;
      font-weight: 700;
      font-size: 18px;
    }
    .badge {
      font-size: 12px;
      font-weight: 600;
      padding: 3px 8px;
      border-radius: 999px;
      background: var(--surface-alt);
      border: 1px solid var(--border);
      color: var(--muted);
    }
    .badge.live { color: var(--ok); border-color: #bbf7d0; background: #f0fdf4; }
    .badge.offline { color: var(--warn); border-color: #fde68a; background: #fffbeb; }
    .controls {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 8px;
    }
    input, select, button {
      font: inherit;
      font-size: 14px;
      border-radius: 8px;
      border: 1px solid var(--border);
      padding: 7px 11px;
      background: var(--surface);
      color: var(--text);
    }
    button {
      cursor: pointer;
      font-weight: 600;
    }
    button.primary {
      background: var(--primary);
      border-color: var(--primary);
      color: #fff;
    }
    button.primary:hover { background: var(--primary-hover); }
    button.secondary { background: var(--surface-alt); }
    button.danger { color: var(--danger); border-color: #fecaca; background: #fef2f2; }
    main {
      max-width: 1200px;
      margin: 0 auto;
      padding: 18px 20px 32px;
      display: grid;
      gap: 16px;
    }
    .toolbar {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 12px;
      display: flex;
      flex-wrap: wrap;
      gap: 8px;
      align-items: center;
      justify-content: space-between;
    }
    .task-form {
      display: flex;
      flex-wrap: wrap;
      gap: 8px;
      flex: 1;
      min-width: 260px;
    }
    .task-form input[name="title"] { flex: 1; min-width: 180px; }
    .board {
      display: grid;
      grid-template-columns: repeat(3, minmax(0, 1fr));
      gap: 14px;
    }
    @media (max-width: 820px) {
      .board { grid-template-columns: 1fr; }
    }
    .col {
      background: var(--surface-alt);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 12px;
      min-height: 280px;
      display: flex;
      flex-direction: column;
      gap: 10px;
    }
    .col-head {
      display: flex;
      align-items: center;
      justify-content: space-between;
      font-weight: 700;
      font-size: 14px;
      text-transform: uppercase;
      letter-spacing: 0.04em;
      color: var(--muted);
    }
    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 10px 12px;
      display: flex;
      flex-direction: column;
      gap: 8px;
      box-shadow: 0 1px 2px rgba(16, 24, 40, 0.04);
    }
    .card-title { font-weight: 600; font-size: 14px; word-break: break-word; }
    .card-meta { font-size: 12px; color: var(--muted); }
    .card-actions {
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
    }
    .card-actions button {
      padding: 4px 8px;
      font-size: 12px;
    }
    .activity {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 12px;
      padding: 12px 14px;
    }
    .activity h3 {
      margin: 0 0 8px;
      font-size: 14px;
      color: var(--muted);
      text-transform: uppercase;
      letter-spacing: 0.04em;
    }
    .activity ul {
      list-style: none;
      margin: 0;
      padding: 0;
      display: grid;
      gap: 6px;
      font-size: 13px;
    }
    .activity li {
      display: flex;
      justify-content: space-between;
      gap: 12px;
      border-bottom: 1px solid var(--surface-alt);
      padding-bottom: 4px;
    }
    .empty { color: var(--muted); font-size: 13px; padding: 8px 0; }
  </style>
</head>
<body>
  <header>
    <div class="brand">
      <span>Eggs Kanban</span>
      <span id="ws-badge" class="badge">Connecting...</span>
      <span id="tenant-badge" class="badge"></span>
    </div>
    <div class="controls">
      <input id="ws-input" type="text" placeholder="workspace (e.g. acme)" aria-label="Workspace" />
      <button id="switch-btn" class="secondary" type="button">Switch Workspace</button>
    </div>
  </header>

  <main>
    <section class="toolbar">
      <form id="add-form" class="task-form">
        <input id="title-input" name="title" type="text" placeholder="New task title..." required />
        <select id="priority-input" name="priority">
          <option value="normal">Normal</option>
          <option value="high">High</option>
          <option value="low">Low</option>
        </select>
        <button class="primary" type="submit">Add Task</button>
      </form>
      <button id="alarm-btn" class="secondary" type="button">Auto-Archive Alarm (5s)</button>
    </section>

    <section class="board">
      <div class="col">
        <div class="col-head"><span>To Do</span><span id="count-todo" class="badge">0</span></div>
        <div id="col-todo"></div>
      </div>
      <div class="col">
        <div class="col-head"><span>Doing</span><span id="count-doing" class="badge">0</span></div>
        <div id="col-doing"></div>
      </div>
      <div class="col">
        <div class="col-head"><span>Done</span><span id="count-done" class="badge">0</span></div>
        <div id="col-done"></div>
      </div>
    </section>

    <section class="activity">
      <h3>Activity Log</h3>
      <ul id="activity-list"></ul>
    </section>
  </main>

  <script>
    const parts = location.pathname.split("/").filter(Boolean);
    const workspace = parts[0] === "eggs" && parts[1] ? parts[1] : "default";
    const base = "/eggs/" + encodeURIComponent(workspace);

    document.getElementById("tenant-badge").textContent = "egg: " + workspace;
    document.getElementById("ws-input").value = workspace;

    const wsBadge = document.getElementById("ws-badge");
    const cols = {
      todo: document.getElementById("col-todo"),
      doing: document.getElementById("col-doing"),
      done: document.getElementById("col-done"),
    };
    const counts = {
      todo: document.getElementById("count-todo"),
      doing: document.getElementById("count-doing"),
      done: document.getElementById("count-done"),
    };
    const activityList = document.getElementById("activity-list");

    function render(board) {
      const grouped = { todo: [], doing: [], done: [] };
      for (const t of board.tasks || []) {
        if (grouped[t.status]) grouped[t.status].push(t);
      }
      for (const status of ["todo", "doing", "done"]) {
        const container = cols[status];
        container.innerHTML = "";
        counts[status].textContent = String(grouped[status].length);
        if (grouped[status].length === 0) {
          const empty = document.createElement("div");
          empty.className = "empty";
          empty.textContent = "No tasks";
          container.appendChild(empty);
          continue;
        }
        for (const t of grouped[status]) {
          const card = document.createElement("div");
          card.className = "card";

          const title = document.createElement("div");
          title.className = "card-title";
          title.textContent = t.title;
          card.appendChild(title);

          const meta = document.createElement("div");
          meta.className = "card-meta";
          meta.textContent = "#" + t.id + " · " + t.priority;
          card.appendChild(meta);

          const actions = document.createElement("div");
          actions.className = "card-actions";
          for (const next of ["todo", "doing", "done"]) {
            if (next === t.status) continue;
            const btn = document.createElement("button");
            btn.type = "button";
            btn.className = "secondary";
            btn.textContent = "Move to " + next;
            btn.onclick = () => api("PATCH", "/api/tasks/" + t.id, { status: next });
            actions.appendChild(btn);
          }
          const del = document.createElement("button");
          del.type = "button";
          del.className = "danger";
          del.textContent = "Delete";
          del.onclick = () => api("DELETE", "/api/tasks/" + t.id);
          actions.appendChild(del);

          card.appendChild(actions);
          container.appendChild(card);
        }
      }

      activityList.innerHTML = "";
      const items = board.activity || [];
      if (items.length === 0) {
        const li = document.createElement("li");
        li.className = "empty";
        li.textContent = "No activity yet";
        activityList.appendChild(li);
      } else {
        for (const ev of items) {
          const li = document.createElement("li");
          const msg = document.createElement("span");
          msg.textContent = "[" + ev.kind + "] " + ev.detail;
          const ts = document.createElement("span");
          ts.className = "card-meta";
          ts.textContent = new Date(ev.created_at).toLocaleTimeString();
          li.appendChild(msg);
          li.appendChild(ts);
          activityList.appendChild(li);
        }
      }
    }

    async function api(method, path, body) {
      const res = await fetch(base + path, {
        method,
        headers: body ? { "content-type": "application/json" } : {},
        body: body ? JSON.stringify(body) : undefined,
      });
      if (res.ok) {
        const data = await res.json();
        if (data && data.tasks) render(data);
      }
    }

    document.getElementById("add-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const titleEl = document.getElementById("title-input");
      const prioEl = document.getElementById("priority-input");
      const title = titleEl.value.trim();
      if (!title) return;
      await api("POST", "/api/tasks", { title, priority: prioEl.value });
      titleEl.value = "";
    });

    document.getElementById("alarm-btn").addEventListener("click", async () => {
      await api("POST", "/api/alarm", { in_ms: 5000 });
    });

    document.getElementById("switch-btn").addEventListener("click", () => {
      const next = document.getElementById("ws-input").value.trim().replace(/[^a-zA-Z0-9_-]/g, "");
      if (next) location.href = "/eggs/" + encodeURIComponent(next) + "/";
    });

    function connectWs() {
      const proto = location.protocol === "https:" ? "wss:" : "ws:";
      const ws = new WebSocket(proto + "//" + location.host + base + "/ws");
      ws.onopen = () => {
        wsBadge.textContent = "Live";
        wsBadge.className = "badge live";
      };
      ws.onmessage = (ev) => {
        try {
          const data = JSON.parse(ev.data);
          if (data && data.tasks) render(data);
        } catch {}
      };
      ws.onclose = () => {
        wsBadge.textContent = "Reconnecting...";
        wsBadge.className = "badge offline";
        setTimeout(connectWs, 1500);
      };
    }

    api("GET", "/api/board");
    connectWs();
  </script>
</body>
</html>
`;
