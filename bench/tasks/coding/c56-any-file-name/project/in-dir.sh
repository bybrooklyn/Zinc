#!/usr/bin/env bash
# in-dir.sh DIR COMMAND [ARGS...]: run the command in that folder, with the shop's umask.
# (goes through a shell so that the umask is set for it)
dir=$1
shift
sh -c "umask 002; cd $dir && $*"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
