#!/usr/bin/env python3
"""Says what a JPEG knows about itself: python3 tools/exif.py FILE..."""
import struct
import sys

TAGS = {0x0110: 'Model', 0x9003: 'DateTimeOriginal', 0x9011: 'OffsetTimeOriginal'}


def read(path):
    with open(path, 'rb') as f:
        data = f.read()
    at = data.find(b'Exif\0\0')
    if at < 0:
        return {}
    tiff = data[at + 6:]
    e = '<' if tiff[:2] == b'II' else '>'
    out, todo = {}, [struct.unpack(e + 'I', tiff[4:8])[0]]
    while todo:
        ifd = todo.pop()
        for i in range(struct.unpack(e + 'H', tiff[ifd:ifd + 2])[0]):
            tag, kind, count, value = struct.unpack(e + 'HHII', tiff[ifd + 2 + 12 * i:ifd + 14 + 12 * i])
            if tag == 0x8769:
                todo.append(value)
            elif tag in TAGS and kind == 2:
                raw = tiff[value:value + count] if count > 4 else struct.pack(e + 'I', value)[:count]
                out[TAGS[tag]] = raw.rstrip(b'\0').decode('ascii', 'replace')
    return out


if __name__ == '__main__':
    for p in sys.argv[1:]:
        print(p, read(p))
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
