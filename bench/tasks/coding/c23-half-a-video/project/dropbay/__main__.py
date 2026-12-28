import argparse, os, secrets, signal, sys

from . import VERSION, logbook, server


def main(argv=None):
    ap = argparse.ArgumentParser(prog="dropbay")
    ap.add_argument("folder")
    ap.add_argument("--write", "-w", action="store_true", help="let them upload, rename and delete")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--version", action="version", version=VERSION)
    args = ap.parse_args(argv)
    folder = os.path.abspath(os.path.expanduser(args.folder))
    if not os.path.isdir(folder):
        sys.exit("dropbay: no folder at " + folder)
    key = secrets.token_urlsafe(12)
    srv = server.make(folder, key, args.write, args.port)
    port = srv.server_address[1]
    print("dropbay", VERSION)
    print("  Folder:", folder)
    print("  Access:", "read and write" if args.write else "read-only")
    print()
    print("  Link:  http://localhost:%d/?key=%s" % (port, key))
    print(flush=True)
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        logbook.say("stopped", "")


if __name__ == "__main__":
    main()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
