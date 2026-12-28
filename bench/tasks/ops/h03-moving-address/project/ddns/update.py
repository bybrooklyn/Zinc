#!/usr/bin/env python3
"""Points our DNS at the house again after the address has changed."""
import configparser
import os
import time
import urllib.request

from provider import Zone

HERE = os.path.dirname(os.path.abspath(__file__))


def log(text):
    print(time.strftime('%Y-%m-%d %H:%M:%S'), text, flush=True)


def main():
    cfg = configparser.ConfigParser()
    cfg.read(os.path.join(HERE, 'config.ini'))
    url = os.environ.get('DDNS_IP_URL') or cfg['lookup']['url']
    ip = urllib.request.urlopen(url, timeout=10).read().decode().strip()
    log(f'lookup -> {ip[:60]}')
    with open(os.path.join(HERE, 'last_ip'), 'w') as f:
        f.write(ip + '\n')

    zone = Zone(os.environ.get('DDNS_API') or cfg['provider']['api'], cfg['provider']['zone'], cfg['provider']['token'])
    for r in zone.records():
        if r['type'] == 'A':
            zone.update(r['id'], {'type': 'A', 'name': r['name'], 'content': ip})
            if r['content'] != ip:
                log(f'updated {r["name"]} {r["content"]} -> {ip}')


if __name__ == '__main__':
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
