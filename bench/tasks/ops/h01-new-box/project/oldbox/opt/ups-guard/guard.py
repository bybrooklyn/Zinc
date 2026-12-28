#!/usr/bin/env python3
"""Asks the UPS every half minute; below the limit it stops the stack and powers off."""
import configparser, subprocess, time

c = configparser.ConfigParser()
c.read('/opt/ups-guard/guard.ini')
while True:
    out = subprocess.run(['upsc', c['ups']['name']], capture_output=True, text=True).stdout
    charge = next((int(l.split(':')[1]) for l in out.splitlines() if l.startswith('battery.charge:')), 100)
    if charge < c.getint('ups', 'limit'):
        subprocess.run(['docker', 'compose', '-f', '/srv/docker/compose.yml', 'stop'])
        subprocess.run(['systemctl', 'poweroff'])
    time.sleep(30)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
