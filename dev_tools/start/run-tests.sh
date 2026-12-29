#!/usr/bin/env bash
# Run the tests: the fast ones, or `gpu`, `e2e`, `all` (docs/TESTING.md). More flags go to `zig build`.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
step=test
case "${1:-}" in
    gpu | e2e | all) step="test-$1"; shift ;;
esac
exec nice -n 19 zig build "$step" --release=fast --summary all --test-timeout 10m "$@"
