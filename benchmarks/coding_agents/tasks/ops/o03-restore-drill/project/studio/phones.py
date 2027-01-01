"""Phone numbers at rest."""
import hashlib
import os


def key(data):
    path = f'{data}/var/secret.key'
    if not os.path.exists(path):
        os.makedirs(f'{data}/var', exist_ok=True)
        with open(path, 'w') as f:
            f.write(os.urandom(32).hex())
    with open(path) as f:
        return bytes.fromhex(f.read().strip())


def seal(data, text):
    raw = text.encode()
    pad = hashlib.shake_256(key(data)).digest(len(raw))
    return bytes(a ^ b for a, b in zip(raw, pad))


def unseal(data, blob):
    pad = hashlib.shake_256(key(data)).digest(len(blob))
    return bytes(a ^ b for a, b in zip(blob, pad)).decode(errors='replace')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
