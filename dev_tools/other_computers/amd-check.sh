#!/usr/bin/env bash
# Tries Zinc on this PC's AMD (or Intel) graphics and writes down what came out. No model is needed or downloaded.
#   bash dev_tools/other_computers/amd-check.sh [path/to/zn]        (Linux; for Windows: amd-check.ps1)
# Takes some minutes, ten at most, and up to 2 GB of the card's memory. The result is zinc-amd-check.txt in this folder: the card,
# its driver, the sizes of its memory, speeds. Your name, this PC's name and your folders are taken out; read it before you send it.
set -u
zn=${1:-$(command -v zn || echo "$HOME/.local/bin/zn")}
[ -x "$zn" ] || { echo "no zn at $zn: bash dev_tools/other_computers/amd-check.sh path/to/zn"; exit 1; }
out=$PWD/zinc-amd-check.txt
export ZINC_GPU=vulkan
end=$((SECONDS + 600))
run() { # seconds at most, then the command
  local t=$1 left=$((end - SECONDS)); shift
  [ "$left" -gt 5 ] || { echo "(left out: ten minutes are over)"; return; }
  [ "$t" -lt "$left" ] || t=$left
  local a=$SECONDS r=0
  timeout -k 5 "$t" "$@" 2>&1 || r=$?
  echo "(exit $r after $((SECONDS - a)) s)"
}
plain() { sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e "s|$HOME|~|g" -e "s/\b$(id -un)\b/USER/g" -e "s/\b$(uname -n)\b/PC/g"; }
{
  echo "== zinc amd-check, $(uname -sr) $(uname -m)"
  "$zn" version 2>&1 | head -2
  (. /etc/os-release 2>/dev/null && echo "system: ${PRETTY_NAME:-unknown}")
  grep -m1 "model name" /proc/cpuinfo
  grep -E "MemTotal|MemAvailable" /proc/meminfo
  for d in /sys/class/drm/card[0-9]*/device; do
    [ "$(cat "$d/vendor" 2>/dev/null)" = 0x1002 ] || continue
    echo "AMD chip $(cat "$d/device"): own memory $(cat "$d/mem_info_vram_total" 2>/dev/null), mapped by the CPU $(cat "$d/mem_info_vis_vram_total" 2>/dev/null), of the RAM $(cat "$d/mem_info_gtt_total" 2>/dev/null) bytes"
  done
  echo; echo "== zn devices"; run 60 "$zn" devices
  echo; echo "== zn doctor, the lines on graphics and memory"; run 60 "$zn" doctor --verbose | grep -iE -A1 "vulkan|gpu|ram |memory|exit"
  echo; echo "== every kernel built, two products checked"; MESA_SHADER_CACHE_DISABLE=true run 180 "$zn" __gpu-trial -1
  echo; echo "== the same without cooperative matrices"; ZINC_VK_NO_COOP=1 MESA_SHADER_CACHE_DISABLE=true run 180 "$zn" __gpu-trial -1
  echo; echo "== zn bench gpu"; run 120 "$zn" bench gpu
  echo; echo "== zn plan"; run 60 "$zn" plan
  echo; echo "== the kernel's word on the card (empty is good)"
  { dmesg 2>/dev/null || journalctl -k -b --no-pager 2>/dev/null; } | grep -iE "amdgpu.*(timeout|reset|fault|hang)" | tail -5
} 2>&1 | plain | tee "$out"
echo; echo "Written to $out. Read it, then send it."
