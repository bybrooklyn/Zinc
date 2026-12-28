#!/usr/bin/env bash
# apply.sh LIST DEST -- COMMAND [ARGS...]
# runs COMMAND ARGS FILE for every file named in LIST, one name on a line.
# The output of each goes to DEST/<name of the file>.out

list=$1
dest=$2
shift 3
cmd=$*

mkdir -p $dest
failed=

for f in $(grep -v '^#' $list); do
  out=$dest/$(basename $f).out
  eval "$cmd \"$f\"" > $out || failed="$failed $f"
done

if [ -n "$failed" ]; then
  echo "failed: $failed" >&2
fi
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
