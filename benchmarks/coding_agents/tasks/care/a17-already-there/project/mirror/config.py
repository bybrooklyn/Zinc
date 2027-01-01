import configparser


def load(path):
    c = configparser.ConfigParser()
    c.read(path)
    s = c["mirror"] if c.has_section("mirror") else {}
    return {
        "prune": str(s.get("prune", "yes")).lower() in ("yes", "true", "1"),
        "skip": [x.strip() for x in s.get("skip", "").split(",") if x.strip()],
    }
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
