#!/bin/sh
# runs on the boat house screen
KEY=$(cat /home/pi/kiosk.key)
exec chromium --kiosk "http://files.club.example:8300/kiosk/rota?key=$KEY"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
