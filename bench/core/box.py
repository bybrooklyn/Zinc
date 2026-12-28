"""box.py: one command in a bubblewrap box. It sees /usr read-only, its own HOME, its task folder and what it is given;
no home of the user, no network, no other process. Harness runs reach the model through door.py and nothing else."""
import functools, os, shutil, signal, subprocess, tempfile, time

HOME, WORK = '/home/dev', '/home/dev/project'
CORE = os.path.dirname(os.path.abspath(__file__))
ETC = ('ld.so.cache', 'ld.so.conf', 'ld.so.conf.d', 'ssl', 'ca-certificates', 'pki', 'alternatives', 'java-openjdk', 'nsswitch.conf')


@functools.cache
def rust():
    """The folder of the Rust toolchain. Only that is shown: ~/.cargo can hold a login."""
    try:
        r = subprocess.run(['rustc', '--print', 'sysroot'], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    d = r.stdout.strip()
    return d if r.returncode == 0 and os.path.isdir(d) and not d.startswith('/usr') else None


@functools.cache
def bun():
    """Bun's one program, when it lies in a home folder; only that file is shown."""
    p = shutil.which('bun')
    return os.path.realpath(p) if p and not os.path.realpath(p).startswith('/usr') else None


@functools.cache
def _scope():
    """A memory limit, where systemd can give one: a program that takes everything must not take the desktop along."""
    c = ['systemd-run', '--user', '--scope', '-q', '--collect']
    if shutil.which(c[0]) and subprocess.run(c + ['true'], capture_output=True, env=_outer()).returncode == 0:
        return c
    return None


def _outer():
    """bubblewrap's own environment. The box can read it (/proc/1/environ), so nothing of the user's goes in."""
    return {'PATH': '/usr/local/bin:/usr/bin:/bin', **{k: os.environ[k] for k in ('XDG_RUNTIME_DIR', 'DBUS_SESSION_BUS_ADDRESS') if k in os.environ}}


def tools_env():
    return {'HOME': HOME, 'USER': 'dev', 'LOGNAME': 'dev', 'SHELL': '/bin/bash', 'TERM': 'dumb', 'LANG': 'C.UTF-8', 'TZ': 'UTC', 'TMPDIR': '/tmp',
            'PATH': ':'.join((['/opt/rust/bin'] if rust() else []) + (['/opt/bun'] if bun() else []) + ['/usr/local/bin:/usr/bin:/bin']), 'PYTHONDONTWRITEBYTECODE': '1',
            'GOPATH': '/cache/go', 'GOCACHE': '/cache/go-build', 'GOPROXY': 'off', 'GOFLAGS': '-mod=mod', 'GOTOOLCHAIN': 'local', 'GOTELEMETRY': 'off',
            'ZIG_GLOBAL_CACHE_DIR': '/cache/zig', 'CARGO_HOME': '/cache/cargo', 'CARGO_NET_OFFLINE': 'true',
            'GIT_CONFIG_NOSYSTEM': '1', 'GIT_AUTHOR_NAME': 'Dev', 'GIT_AUTHOR_EMAIL': 'dev@example.org', 'GIT_COMMITTER_NAME': 'Dev', 'GIT_COMMITTER_EMAIL': 'dev@example.org'}


def argv(cmd, *, work, home, cache, etc, ro=(), rw=(), env=None, memory=os.environ.get('ZBENCH_MEMORY', '4G')):
    """What `run` starts: (words before bubblewrap, its options, the command). ro, rw: pairs (path here, path in the box)."""
    limit = _scope() + ['-p', f'MemoryMax={memory}', '-p', 'MemorySwapMax=0', '-p', 'TasksMax=1024', '--'] if _scope() else []
    a = ['--unshare-all', '--die-with-parent', '--new-session', '--hostname', 'devbox', '--uid', '1000', '--gid', '1000', '--clearenv',
          '--ro-bind', '/usr', '/usr', '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp', '--dir', '/etc', '--dir', '/run']
    for d in ('bin', 'sbin', 'lib', 'lib64'):
        if os.path.islink('/' + d):
            a += ['--symlink', os.readlink('/' + d), '/' + d]
        elif os.path.isdir('/' + d):
            a += ['--ro-bind', '/' + d, '/' + d]
    if bun():
        a += ['--ro-bind', bun(), '/opt/bun/bun']
    for n in ETC:
        if os.path.exists('/etc/' + n):
            a += ['--ro-bind', '/etc/' + n, '/etc/' + n]
    for n, text in (('passwd', f'root:x:0:0::/root:/bin/bash\ndev:x:1000:1000::{HOME}:/bin/bash\n'), ('group', 'root:x:0:\ndev:x:1000:\n'), ('hosts', '127.0.0.1 localhost devbox\n')):
        p = os.path.join(etc, n)
        if not os.path.exists(p):
            os.makedirs(etc, exist_ok=True)
            with open(p, 'w') as f:
                f.write(text)
        a += ['--ro-bind', p, '/etc/' + n]
    if rust():
        a += ['--ro-bind', rust(), '/opt/rust']
    a += ['--bind', home, HOME, '--bind', cache, '/cache', '--bind', work, WORK]
    for s, d in ro:
        a += ['--ro-bind', s, d]
    for s, d in rw:
        a += ['--bind', s, d]
    for k, v in {**tools_env(), **(env or {})}.items():
        a += ['--setenv', k, v]
    return limit, a + ['--chdir', WORK], list(cmd)


def run(args, seconds, out, err, stdin=None, stop=None):
    """(exit code, seconds taken, whether the time was up). The box ends with everything in it. bubblewrap reads its
    options from an open file: as arguments, `ps` in the box would show paths of this machine and the task's name. stop: an
    event that ends the box before its time."""
    limit, options, cmd = args
    with open(out, 'wb') as o, open(err, 'wb') as e, tempfile.TemporaryFile() as f:
        f.write(b''.join(x.encode() + b'\0' for x in options))
        f.seek(0)
        t = time.monotonic()
        p = subprocess.Popen(limit + ['bwrap', '--args', str(f.fileno()), '--'] + cmd, pass_fds=[f.fileno()], stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL, stdout=o, stderr=e, env=_outer(), start_new_session=True, close_fds=True)
        late = False
        try:
            if stop:
                while p.poll() is None and not stop.wait(0.05) and time.monotonic() - t < seconds:
                    pass
                if p.poll() is None:
                    raise subprocess.TimeoutExpired(cmd, seconds)
            else:
                p.communicate(stdin, timeout=seconds)
        except subprocess.TimeoutExpired:
            late = not (stop and stop.is_set())
            p.send_signal(signal.SIGTERM)
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
        except BaseException:  # Ctrl+C: nothing of ours stays behind
            p.kill()
            p.wait()
            raise
    return p.returncode, time.monotonic() - t, late


def copy(src, dst):
    """A folder as it is, links and all; without a copy of the bytes where the disk can do that."""
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    subprocess.run(['cp', '-a', '--reflink=auto', src, dst], check=True)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
