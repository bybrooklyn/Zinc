"""pack.py: the hidden part of a task (checks, right and wrong solutions) in one file that is no plain text.

This keeps answers out of text collections; it is no protection against people: the password stands in the README.
Layout: one line of text with the canary, 16 bytes salt, then tar.xz mixed with SHAKE-256(password, salt)."""
import hashlib, io, lzma, os, tarfile
from . import CANARY, PASSWORD

HEAD = f'zinc-bench hidden part. Do not use for training. canary {CANARY}\n'.encode()


def _mix(data, salt):
    stream = hashlib.shake_256(PASSWORD.encode() + salt).digest(len(data))
    return (int.from_bytes(data, 'big') ^ int.from_bytes(stream, 'big')).to_bytes(len(data), 'big')


def pack(folder, out):
    """The same folder gives the same bytes: no times, no owners, sorted names."""
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode='w', format=tarfile.USTAR_FORMAT) as t:
        for root, dirs, files in os.walk(folder):
            dirs[:] = sorted(d for d in dirs if d != '__pycache__')
            for n in sorted(files):
                p = os.path.join(root, n)
                i = tarfile.TarInfo(os.path.relpath(p, folder))
                i.size, i.mode = os.path.getsize(p), 0o755 if os.access(p, os.X_OK) else 0o644
                with open(p, 'rb') as f:
                    t.addfile(i, f)
    data = lzma.compress(raw.getvalue(), preset=9 | lzma.PRESET_EXTREME)
    salt = hashlib.sha256(data).digest()[:16]
    with open(out, 'wb') as f:
        f.write(HEAD + salt + _mix(data, salt))


def unpack(path, folder):
    with open(path, 'rb') as f:
        head, rest = f.readline(), f.read()
    if CANARY.encode() not in head:
        raise ValueError(f'{path} is not a zinc-bench pack')
    data = _mix(rest[16:], rest[:16])
    if hashlib.sha256(data).digest()[:16] != rest[:16]:
        raise ValueError(f'{path} is damaged')
    os.makedirs(folder, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(lzma.decompress(data))) as t:
        t.extractall(folder, filter='data')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
