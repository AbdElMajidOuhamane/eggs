#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"

if [[ ! -x ./zig-out/bin/eggs ]]; then
  echo "Building eggs..."
  zig build
fi

PORT="${PORT:-8787}"

echo "Starting Eggs Kanban on http://127.0.0.1:${PORT}"
echo "Open a workspace: http://127.0.0.1:${PORT}/eggs/acme/"
exec ./zig-out/bin/eggs \
  --entry examples/kanban/app.js \
  --port "$PORT" \
  --idle-ms 15000 \
  --data-dir ./eggs-kanban-data \
  "$@"
