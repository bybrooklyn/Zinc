#!/usr/bin/env bash
# Compiles and runs every code block of every skill, and checks that the files in .wrong/ are refused.
# Usage: skills/check.sh [skill]...   Zig: run as `zbuild bash skills/check.sh`.
# TSC_DIR: a folder with node_modules/typescript and @types/bun. SWIFTC: a swiftc.
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/.check.py" "$@"
