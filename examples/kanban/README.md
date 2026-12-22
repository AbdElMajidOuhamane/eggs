# Eggs Kanban (Fairyfly + Eggs)

A multi-tenant, real-time Kanban workspace built on **Fairyfly** (`ff`) and **Eggs**. Each workspace name in `/eggs/<workspace>/` runs in its own isolated Fairyfly process with its own private SQLite database, real-time WebSocket broadcasts, durable alarms, and automatic idle hibernation.

## Features

- **Per-workspace process & SQLite isolation**: `acme` and `startup` never share memory or database state.
- **Built-in Web UI**: Light-mode 3-column Kanban board (`todo`, `doing`, `done`) served directly by the Egg at `/eggs/<workspace>/`.
- **Real-time WebSocket sync**: Updates from any client broadcast immediately to every open tab in that workspace.
- **Durable alarms & hibernation**: Scheduling an auto-archive alarm (`POST /api/alarm`) wakes a hibernated workspace when the timer fires and archives `done` tasks in `onAlarm(ctx)`.

## Running

```bash
./examples/kanban/run.sh
```

Then open:
- `http://127.0.0.1:8787/eggs/acme/`
- `http://127.0.0.1:8787/eggs/startup/`

## API Endpoints

All paths are prefixed by `/eggs/<workspace>`:

- `GET /` — Built-in Kanban web UI
- `GET /api/board` — Current tasks and recent activity log
- `POST /api/tasks` — Create a task (`{ "title": "...", "priority": "normal" }`)
- `PATCH /api/tasks/:id` — Update `title`, `status`, or `priority`
- `DELETE /api/tasks/:id` — Delete a task
- `POST /api/alarm` — Schedule auto-archive alarm (`{ "in_ms": 5000 }`)
- `GET /ws` — WebSocket upgrade for live board updates
