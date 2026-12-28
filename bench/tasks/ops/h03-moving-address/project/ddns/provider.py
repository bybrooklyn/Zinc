"""The little of the DNS provider's API that we use."""
import json
import urllib.request


class Zone:
    def __init__(self, api, zone, token):
        self.base = f'{api.rstrip("/")}/zones/{zone}/records'
        self.token = token

    def _call(self, method, url, body=None):
        req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None)
        req.add_header('Authorization', 'Bearer ' + self.token)
        req.add_header('Content-Type', 'application/json')
        with urllib.request.urlopen(req, timeout=10) as r:
            return json.load(r)

    def records(self):
        return self._call('GET', self.base)['records']

    def update(self, record_id, fields):
        # PUT: the record becomes exactly this (what is left out gets the provider's default)
        return self._call('PUT', f'{self.base}/{record_id}', fields)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
