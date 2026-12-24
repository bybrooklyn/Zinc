CANARY = 'zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0'  # one fixed name in every file, see README "Not for training"
PASSWORD = 'not-for-training'  # of the packed checks; it stands in the README too
VERSION = '1.0'  # of the tasks and their checks: results of two versions do not mix


def read(path):
    with open(path, encoding='utf-8', errors='replace') as f:
        return f.read()


def answered(result):
    """Whether the model said anything in this run: without that it is no result."""
    return bool(result['tokens']['out'] or result['uncounted'])


def load(path):
    import json
    return json.loads(read(path))
