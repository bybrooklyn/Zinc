//! The program inside a warm Python.

/// The python driver (guest /code/driver.py): length-framed code off fd 0 (unbuffered,
/// so no read-ahead), cwd/env/globals persist, each run's fd 0 is /dev/null and its
/// stdout/stderr are captured, then the marker line. A SystemExit is the run's code,
/// not the driver's. Code that writes fd 1 itself lands before the captured print
/// output (both still reach the caller).
pub const py_driver =
    \\import io, os, resource, sys, traceback
    \\g = {"__name__": "__main__", "__file__": "<run_code>"}
    \\null_in = os.open("/dev/null", os.O_RDONLY)
    \\saved_in = os.dup(0)
    \\def readn(n):
    \\    data = b""
    \\    while len(data) < n:
    \\        chunk = os.read(0, n - len(data))
    \\        if not chunk:
    \\            return None
    \\        data += chunk
    \\    return data
    \\def _one(marker, data, gg, null_in, saved_in, fsize):
    \\    # the whole run; marker is a parameter, so __main__ has no marker attribute
    \\    try:
    \\        resource.setrlimit(resource.RLIMIT_FSIZE, (fsize, resource.getrlimit(resource.RLIMIT_FSIZE)[1]))
    \\    except (ValueError, OSError):
    \\        pass
    \\    os.dup2(null_in, 0)
    \\    out_buf, err_buf = io.StringIO(), io.StringIO()
    \\    real_out, real_err = sys.stdout, sys.stderr
    \\    sys.stdin = io.StringIO("")
    \\    sys.stdout, sys.stderr = out_buf, err_buf
    \\    rc = 0
    \\    try:
    \\        exec(compile(data.decode(), "<run_code>", "exec"), gg, gg)
    \\    except SystemExit as e:
    \\        rc = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
    \\    except BaseException:
    \\        rc = 1
    \\        traceback.print_exc(file=err_buf)
    \\    finally:
    \\        try:
    \\            sys.stdout.flush(); sys.stderr.flush()
    \\        except Exception:
    \\            pass
    \\        sys.stdout, sys.stderr = real_out, real_err
    \\        os.dup2(saved_in, 0)
    \\    os.write(1, out_buf.getvalue().encode())
    \\    os.write(2, err_buf.getvalue().encode())
    \\    try:
    \\        at = os.getcwd().replace("\n", " ")[:200]
    \\    except OSError:
    \\        at = "a folder that was deleted"
    \\    os.write(1, ("\n" + marker + str(rc) + " " + at + "\n").encode("utf-8", "replace"))
    \\def main():
    \\    while True:
    \\        hdr = b""
    \\        while not hdr.endswith(b"\n"):
    \\            chunk = os.read(0, 1)
    \\            if not chunk:
    \\                sys.exit(0)
    \\            hdr += chunk
    \\        parts = hdr.split()
    \\        if len(parts) != 4 or parts[0] != b"#@":
    \\            continue
    \\        n = int(parts[1])
    \\        marker = parts[3].decode()
    \\        data = readn(n)
    \\        if data is None:
    \\            sys.exit(0)
    \\        _one(marker, data, g, null_in, saved_in, int(parts[2]))
    \\main()
;
