#!/usr/bin/env bash
# Speed and quality on the real model: decode, prefill and KL. Flags go to `zn bench model`; `--dry` uses the
# tiny test model instead.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
[[ -x zig-out/bin/zn ]] || zig build --release=fast -Dcpu=native
exec zig-out/bin/zn bench model "$@"
