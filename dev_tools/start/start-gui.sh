#!/usr/bin/env bash
# Start the Zinc server with its chat UI and open it in the browser (needs bun). Port: ZINC_PORT, 8080 by
# default; flags go to `zn serve`.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
port=${ZINC_PORT:-8080}
url="http://127.0.0.1:$port"
dev_tools/web_page/get-ui.sh build/ui
zig build --release=fast -Dcpu=native -Dui=on
zig-out/bin/zn serve --port "$port" "$@" &
server=$!
trap 'kill "$server" 2>/dev/null || true' INT TERM
until curl -fs "$url/health" >/dev/null 2>&1; do
    kill -0 "$server" 2>/dev/null || { wait "$server"; exit; }
    sleep 1
done
if command -v xdg-open >/dev/null; then xdg-open "$url" >/dev/null 2>&1 || true
elif command -v open >/dev/null; then open "$url" || true
fi
echo "Zinc is at $url (Ctrl+C stops it)"
wait "$server"
