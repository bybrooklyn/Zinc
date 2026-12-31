#!/usr/bin/env bash
# Start the Zinc server on http://127.0.0.1:8080. Builds zn first if there is none; flags go to `zn serve`.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
[[ -x zig-out/bin/zn ]] || zig build --release=fast -Dcpu=native
exec zig-out/bin/zn serve "$@"
