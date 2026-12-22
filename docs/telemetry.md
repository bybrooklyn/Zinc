# Telemetry

Off by default, and only ever on if you say so (`zn setup` asks once at a terminal, default No; `--yes` and a
setup with no terminal never turn it on).
Turn it on with `zn telemetry on`, off again with `zn telemetry off` (or `ZINC_TELEMETRY=0`, which always wins).
A report holds only: zn version/commit, OS/arch, CPU model, GPU name + driver, total RAM, the command name
(not its arguments; "other" for anything that is not a zn command), the error name and stack trace, the time,
a random install id (made on this machine, from nothing about it, so reports from one install group together),
and the last 200 lines of zn's own log output — scrubbed
(home, user and host names, e-mails, IP addresses, token-looking strings and absolute paths outside zn's data
folder). Never prompts, model output, file contents, tool arguments/results, environment, conversations or
hostnames. Reports are written to `~/.zinc/telemetry/outbox/` on a crash or fatal error and sent from there
on the next start (max 5 per start, 64 KB each, deleted after a 2xx; kept at most 20 and 7 days).
See exactly what would be sent: `zn telemetry preview`. See the state: `zn telemetry status`.
