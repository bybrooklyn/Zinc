"""depot.ini. A missing file or key means the value below."""
import configparser
from dataclasses import dataclass


@dataclass
class Limits:
    file_bytes: int = 8 * 1024 * 1024
    batch_bytes: int = 256 * 1024 * 1024
    files: int = 400


def load(path):
    cp = configparser.ConfigParser()
    cp.read(path)
    lim = Limits()
    if cp.has_section("limits"):
        for key in ("file_bytes", "batch_bytes", "files"):
            if cp.has_option("limits", key):
                setattr(lim, key, cp.getint("limits", key))
    return lim
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
