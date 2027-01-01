#!/bin/sh
set -e
here=$(dirname "$(readlink -f "$0")")
mkdir -p ~/.local/bin ~/.config/autostart
cp "$here"/bin/* ~/.local/bin/
cp "$here"/login/deskfix.desktop ~/.config/autostart/
echo installed
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
