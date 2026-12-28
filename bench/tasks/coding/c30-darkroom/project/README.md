# darkroom

Repacks finished shoots on the studio's file server at night so the drives do not fill up. Raw files are rewritten in
place, so two things matter more than speed:

 * a shoot that any program is using is left alone. If we cannot tell, we leave it alone.
 * the way of repacking depends on the filesystem the shoot lives on (see darkroom/plan.py).

    python3 -m darkroom check SHOOT            what would happen to it, and why
    python3 -m darkroom run SHOOTS_DIR         the nightly run

Both take --proc DIR and --mounts FILE (defaults /proc and /proc/self/mountinfo), handy for looking at a saved
snapshot from the server.

In code: `procs.usage(folder, proc_root, me)` says who uses a folder (me: our own process id), and
`mounts.lookup(path, mountinfo_text)` gives the mount a path is on. The nightly script and the web page call these.

Programs on the server: some run sandboxed (the viewer), their paths in /proc are relative to the sandbox, which
/proc/PID/root points at. darkroom itself starts helpers (the thumbnailer) while it works.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
