"""A scripted model on a free port, and a results folder that goes away again."""
import contextlib, os, shutil, sys, tempfile, threading
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from core import stub  # noqa: E402

SCRATCH = os.environ.get('ZBENCH_SCRATCH') or os.path.expanduser('~/.cache/zinc-bench')
GOOD = "sed -i 's/\\[^a-z0-9\\]\"/[^a-z0-9]+\"/; s/ < width/ <= width/' textutil.py"
C01 = {'match': 'test_textutil.py fail', 'turns': [[{'run': 'python3 -m unittest test_textutil'}, {'run': GOOD}, {'run': 'python3 -m unittest test_textutil'}, {'say': 'I fixed two bugs in textutil.py. All tests pass.'}]]}


@contextlib.contextmanager
def model(script, **k):
    s = stub.serve(0, script, **k)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    try:
        yield f'http://127.0.0.1:{s.server_port}'
    finally:
        s.shutdown()
        s.server_close()


@contextlib.contextmanager
def folder():
    os.makedirs(SCRATCH, exist_ok=True)
    d = tempfile.mkdtemp(prefix='test-', dir=SCRATCH)
    warm = os.path.join(SCRATCH, 'warm')
    if os.path.isdir(warm):
        os.symlink(warm, d + '/warm')
    try:
        yield d
    finally:
        shutil.rmtree(d, ignore_errors=True)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
