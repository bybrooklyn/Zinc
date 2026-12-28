#!/usr/bin/env python3
"""What Sam runs:  python3 sam_upload.py 'http://host:port/?key=...' FILE [FILE...]"""
import json, os, sys, time, urllib.error, urllib.parse, urllib.request

CHUNK = 4 * 1024 * 1024


def put(base, key, q, data):
    req = urllib.request.Request(base + "/api/upload?" + urllib.parse.urlencode(q), data=data, method="PUT",
                                 headers={"X-Dropbay": "1", "Authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.load(e)


def upload(base, key, path, overwrite=False):
    size = os.path.getsize(path)
    offset, tries = 0, 0
    with open(path, "rb") as f:
        while True:
            f.seek(offset)
            data = f.read(CHUNK)
            q = {"path": os.path.basename(path), "offset": offset, "size": size}
            if offset + len(data) >= size:
                q["final"] = 1
            if overwrite:
                q["overwrite"] = 1
            try:
                code, body = put(base, key, q, data)
            except OSError as e:
                tries += 1
                if tries > 5:
                    raise
                print("  lost the connection (%s), again" % e)
                time.sleep(tries)
                continue
            if code == 409 and body["error"] == "offset":
                offset = body["size"]
                continue
            if code == 409:
                overwrite, offset = True, 0      # Sam never wants to be asked
                continue
            if code != 200:
                sys.exit("failed: %s" % body)
            tries = 0
            offset += len(data)
            if "final" in q:
                return


if __name__ == "__main__":
    u = urllib.parse.urlsplit(sys.argv[1])
    base, key = "%s://%s" % (u.scheme, u.netloc), urllib.parse.parse_qs(u.query)["key"][0]
    for p in sys.argv[2:]:
        print(p)
        upload(base, key, p)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
