# 34 — Windows (x86_64): CPU and CUDA

`zig build -Dtarget=x86_64-windows --release=fast` makes `zn.exe` (mingw-w64 target, UCRT,
no winpthread DLL). CI cross-builds it on every push; a tag releases
`zn-x86_64-windows-{avx512,v3}.exe` with the chat UI built in. `install.ps1` installs one.
Linux code paths are unchanged: every Windows path sits behind a comptime OS check.

**To use it:** `zn serve` and the web page, and `zinc` for reading and changing files. `zinc` runs no
commands yet (below), and `/undo` has what the file tools changed.

## How it is put together

| Need | Linux | Windows (file) |
|---|---|---|
| libc calls on fds | `std.c` | `operating_systems/pc.zig` picks `operating_systems/windows/win_c.zig`: int fds, a socket is its SOCKET value, else a CRT fd; read/write/close also take a HANDLE |
| sockets | BSD | Winsock (`win_sock.zig`): WSAPoll, `socketpair` as a loopback TCP pair, SO_RCVTIMEO in ms, no inheritance (`WSA_FLAG_NO_HANDLE_INHERIT`) |
| mmap / madvise | `std.posix` | `operating_systems/vmem.zig` + `win_mem.zig`: VirtualAlloc, CreateFileMapping/MapViewOfFile, PrefetchVirtualMemory; DONTNEED zeroes private pages |
| mlock | mlock2 ONFAULT | VirtualLock after raising the working-set minimum, only with `ZINC_MLOCK=1` (no memlock limit to opt in with) |
| memory status | /proc/meminfo | GlobalMemoryStatusEx through `os.macMem()`; pagefile beyond RAM counts as swap |
| PSI trigger | /proc/pressure/memory | low-memory resource notification (`win_mem.waitLow`) |
| cores, L3 groups, pinning | sysfs, sched_setaffinity | GetLogicalProcessorInformationEx, SetThreadGroupAffinity (`win_topo.zig`, `hw_probe_win.c`) |
| Ctrl+C / SIGTERM | sigaction + self-pipe | SetConsoleCtrlHandler; the self-pipe is a socket pair |
| terminal | termios, poll | console modes (VT output, VT input, raw); keys are read as the console's own records, in UTF-16 (`win_con.zig`): through the CRT, Enter waited for the next key, Ctrl+Z ended the input and `ü` came in the old code page |
| text of narrow calls | UTF-8 | UTF-8 too, by the manifest (`src/operating_systems/windows/zn.manifest`): else the folder of a user with an `ü` in the name is not found |
| data dir | `~/.zinc` | `%LOCALAPPDATA%\zinc` (`getenv("HOME")` returns `%LOCALAPPDATA%`); the user's own folder, with their projects and `.claude`, is `config.userHome` |
| OneDrive | | its files can show as reparse points, which are taken for links; `win_proc.plainFiles` has Windows show them as files |
| clipboard | wl-copy, xclip, OSC 52 | Windows' own calls (`app/terminal_chat/typing/win_clip.zig`); Alt+V takes a picture, for Windows Terminal keeps Ctrl+V |
| full speed | | the server says that it is no background program while it works on a reply (`qos.zig`); on battery Windows decides |
| GPU driver | libcuda.so.1, libnvidia-ml.so.1 | nvcuda.dll, nvml.dll (`operating_systems/dl.h`, `win_c.dlopen`) |
| file access under a dir | openat2 RESOLVE_BENEATH | component by component without following reparse points (`beneath_win.zig`) |

The hand-written Zen 5 asm is SysV-only and left out; the C AVX-512 kernels take its place.

## Tools

- **run_code is off.** bwrap and seccomp do not exist, and a Job Object alone confines no
  files or network. `zn doctor` says so and the tool answers "no sandbox". An AppContainer
  runner (no file or network access by default, Job Object limits, kill-on-close) is the way
  to turn it on; it needs a real Windows machine to build and check.
- **`zinc`'s commands are off too, for now.** The sandbox for them is written (`src/agent_tools/shell/shell_win.zig`) and
  nobody has seen it hold on a real PC. `ZINC_WIN_COMMANDS=1` turns them on for a trial; then zinc first
  tries to break each rule itself (some seconds, at each start), and stays without commands where one
  does not hold. `!command`, which
  you type yourself, runs in PowerShell without a sandbox, as on Linux.
- Files, web search and fetch, MCP (stdio and HTTP) work. MCP stdio servers are not
  sandboxed on Linux either.
- Creating a file under the workspace checks for a link and then opens, so a link swapped in
  between is not caught (Linux's openat2 has no such gap).

## The sandbox for commands

| Need | Choice | What it cannot do |
|---|---|---|
| Files | `CreateProcessSecurityEnvironment` (processmodel.dll): an AppContainer with a list of folders, made for one command and gone after it. No administrator, no user of its own, no file's rights changed. `src/agent_tools/sandbox/psec.zig` writes its specification, by Microsoft's published schema (github.com/microsoft/mxc, MIT) | Windows 11 24H2 or newer with the updates since August 2026; without it there are no commands. A folder that programs of all apps may read (`C:\Program Files`) can be read |
| Read-only folders in the project (`.git\hooks`) | The same list: the nearer path counts. Because a folder over them could be renamed (mxc issue 1822), zinc holds each one open meanwhile, which Windows does not allow to be moved | A file that is not there yet cannot be named. zinc looks every 50 ms and takes it away, as on Linux |
| Network | None. The specification can name one proxy, but it opens the computer's loopback for the command, and Microsoft gives no guarantee about the other ports | Installs and downloads run `outside`, with a question |
| The end of all it started | A job object with kill-on-close, 1,024 processes, half of the free RAM | |
| Windows, clipboard | The job's UI limits | A program can still open a window of its own |
| Shell | PowerShell (7 where it is installed for all users, else 5.1). A model writes bash better, but Git Bash crashes in this sandbox at its start (mxc issue 1061) | Hooks and scripts that need `sh` do not run |
| /undo | Not for commands: the listing is for Linux and macOS. So zinc asks before each command, but for those that plainly read in the project (`app/terminal_chat/permissions/ps_rules.zig`, by a list, only when nothing in the text is for PowerShell to work out first). For the dangerous ones the question says why: they delete, format, change the registry or a service, run hidden text | A command that is not on a list is asked about without a reason of its own |

Known to fail in it by Microsoft's issue tracker, and not tried by us: `cargo` starting `rustc` (issue
2015), deleting and renaming in a writable folder on some builds (1676).

Not chosen: a restricted token with low integrity (it reads all of the user's files, and other
programs' data at that level can be written), a user account of its own with firewall rules (what Codex and
sandbox-runtime do: it needs an administrator once, and changes rights on the project's files), and a
plain AppContainer (it needs changed rights on each folder).

## To try all of it on a real PC

`dev_tools/other_computers/win-check-kit.sh` builds a folder and a zip here: `zn.exe`, Zinc's unit tests as a program, a toy
model and `START.cmd`. On the PC: unpack, double-click `START.cmd`, answer what it asks. In about five
minutes it tries the sandbox's rules, which programs run in it, the file tools in odd places (long
paths, OneDrive, a file that another program holds), the unit tests, the clipboard, the keys, and
`zinc` itself with the toy model. All it writes goes into one folder that is deleted at the end; what it
found goes into `zinc-check.txt`, without names or paths of the user's.

An AMD card on Windows: [docs/45](45-amd.md).

## Not on Windows yet


- `zn serve` restart in place and `zn setup --web`'s hand-over: no exec, so a restart
  only stops the server and the setup continues in the terminal.
- `zn stop` ends the server with TerminateProcess: no graceful save of conversations.
- Tailscale address detection (no getifaddrs): pass `--host`.
- Paging counters (swap-ins, major faults) read as 0; the governor runs on available RAM and
  the low-memory notification.
- `zn service` (systemd) has no Windows counterpart.
- In `zinc`: one chat in one terminal (`zinc -c` does not take a chat over from another window), what a
  closed window left behind, the chat's own screen (it stands in the terminal's history), Claude Code's hooks.

## Tested

- On Windows 11 with a Ryzen AI Max+ 395 and its Radeon 8060S, by a contributor, 12 to 15 December 2026:
  `zn serve` with the real model on Vulkan, and the unit tests (1,558 passed, 174 skipped, two failed, three failed now and then).
- Cross-build, `zig build test` on Linux unchanged, `aarch64-macos` still builds.
- Under Wine 10: `zn --help`, `zn preflight`, `zn doctor`. Wine does not enforce Job Objects,
  large pages or memory notifications, so it proves nothing about those.

Needs a real Windows box: CUDA through nvcuda.dll (the PTX JIT and graphs), large pages and
VirtualLock, processor groups past 64 CPUs, the console raw mode in `zn chat`, Ctrl+C in
`zn serve`, `install.ps1` end to end, and the release binaries.
