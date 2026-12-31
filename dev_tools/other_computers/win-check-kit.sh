#!/bin/bash
# win-check-kit.sh [OUT]: a folder and a zip for dev_tools/other_computers/win-check.ps1 on a real Windows PC: zn.exe and Zinc's
# unit tests as a program, both cross-built here, a toy model of 1 MB, and START.cmd to double-click.
# The build goes through $ZBUILD (a wrapper that takes a command), when it is set.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=${1:-zig-out/win-check}
rm -rf "$out" "$out.zip"; mkdir -p "$out/src"
p=$(mktemp -d); trap 'rm -rf "$p"' EXIT
$ZBUILD zig build install test-exe -j1 --release=safe -Dtarget=x86_64-windows -Dcpu=x86_64_v3 -Dui=off --prefix "$p"
cp "$p/bin/zn.exe" "$p/bin/zn-tests.exe" "$out/"
cp dev_tools/other_computers/win-check.ps1 "$out/"
cp -r src/tests/testdata "$out/src/"
# (a file that came from another computer carries a mark, and Windows asks about each of them)
printf '%s\r\n' '@echo off' 'cd /d "%~dp0"' \
  'powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -Recurse | Unblock-File"' \
  'powershell -NoProfile -ExecutionPolicy Bypass -File win-check.ps1 %*' 'echo.' 'pause' > "$out/START.cmd"
(cd "$(dirname "$out")" && python3 -m zipfile -c "$(basename "$out").zip" "$(basename "$out")")
ls -la "$out" "$(dirname "$out")/$(basename "$out").zip"
