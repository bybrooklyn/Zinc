#!/usr/bin/env bash
# The whole install.sh against a made-up release, in throwaway homes. curl is a stub that
# serves a folder: nothing is downloaded, nothing outside the temporary folder is written.
# Run: bash tools/install_test.sh [install.sh]
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
script="$(cd "$(dirname "${1:-install.sh}")" && pwd)/$(basename "${1:-install.sh}")"
failures=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# --- a release: one program under every Linux and macOS name, its sums; and the stubs
mkdir -p "$tmp/rel" "$tmp/stub"
printf '#!/bin/sh\n[ "$1" = setup ] && exit "${SETUP_RC:-0}"\necho "zn 1.0.0 ($1)"\n' > "$tmp/prog"
for n in zn-x86_64-linux-avx512 zn-x86_64-linux-v3 zn-aarch64-linux zn-aarch64-macos; do cp "$tmp/prog" "$tmp/rel/$n"; done
sums() { (cd "$tmp/rel" && { sha256sum zn-* 2>/dev/null || shasum -a 256 zn-*; } > SHA256SUMS); }
sums
cat > "$tmp/stub/curl" <<'S'
#!/bin/sh
[ "${NET:-up}" = up ] || { echo "curl: (7) no network" >&2; printf 000; exit 7; }
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -w) shift ;; http*) url="$1" ;; esac; shift; done
f="$REL/${url##*/}"
[ -f "$f" ] || { echo "curl: (22) 404" >&2; printf 404; exit 22; }
cp "$f" "$out"; printf 200
S
printf '#!/bin/sh\necho "$0 $*" >> "$HOME/built"\nexit 1\n' | tee "$tmp/stub/git" > "$tmp/stub/zig"
chmod +x "$tmp"/stub/*
run() { # <home> [VAR=value...]: the installer without a terminal; its text in $tmp/out
  local h="$tmp/$1"; shift; mkdir -p "$h"
  env -i HOME="$h" REL="$tmp/rel" PATH="$tmp/stub:/usr/bin:/bin" SHELL=/bin/zsh \
    ZINC_RELEASE_URL=http://release.test/v1.0.0 "$@" "$(command -v setsid || echo env)" bash "$script" > "$tmp/out" 2>&1 < /dev/null
}
says() { grep -Fq -- "$1" "$tmp/out"; }

# --- a plain install
if run plain && [ -x "$tmp/plain/.local/bin/zn" ] && says "Installed:" && [ ! -e "$tmp/plain/built" ]; then ok "a release installs"; else bad "a release does not install"; fi
[ "$(readlink "$tmp/plain/.local/bin/zinc")" = zn ] && ok "zinc and zn are one program" || bad "no zinc beside zn"
if ! command -v setsid >/dev/null || says "No terminal to ask questions on"; then ok "without a terminal it says how to set up later"; else bad "without a terminal the setup fails and nothing is said"; fi
says ".local/bin:\$PATH\"' >> ~/.zshrc" && ok "it says how zinc gets on the PATH for good" || bad "no line for the PATH"
run skip ZINC_SKIP_SETUP=1; says ">> ~/.zshrc" && ok "also when the setup is skipped" || bad "a skipped setup leaves out the PATH line"
run onpath PATH="$tmp/stub:/usr/bin:/bin:$tmp/onpath/.local/bin"; ! says ">> ~/" && ok "and not when it is there already" || bad "a PATH line although the folder is on the PATH"

# --- what must not install, and must not start compiling either
refused() { # <home> <description> <text>: exit 1, that text, no zn, nothing built
  local rc=$?
  if [ "$rc" = 1 ] && says "$3" && [ ! -e "$tmp/$1/.local/bin/zn" ] && [ ! -e "$tmp/$1/built" ]; then ok "$2"; else bad "$2 (rc=$rc)"; fi
}
run offline NET=down; refused offline "a network that fails is no reason to compile" "check the network"
cp "$tmp/rel/SHA256SUMS" "$tmp/good"; sed 's/^./0/;s/^\(.\)./\10/' "$tmp/good" > "$tmp/rel/SHA256SUMS"
run sum; refused sum "a wrong checksum is refused" "checksum of"
for n in "$tmp"/rel/zn-*; do printf '#!/bin/sh\necho "no such loader" >&2; exit 127\n' > "$n"; done; sums
run nostart; refused nostart "a program that does not start is refused" "does not start on this system"
mkdir -p "$tmp/keep/.local/bin"; echo old > "$tmp/keep/.local/bin/zn"
run keep; [ "$(cat "$tmp/keep/.local/bin/zn")" = old ] && [ ! -e "$tmp/keep/.local/bin/.zn.new" ] && ok "and the zn that was there stays" || bad "a program that does not start replaced the old one"
for n in "$tmp"/rel/zn-*; do cp "$tmp/prog" "$n"; done; sums
mv "$tmp/rel" "$tmp/away"; mkdir "$tmp/rel"
run none; [ -s "$tmp/none/built" ] && ok "a release without a program for this CPU is built from source" || bad "no source build when there is no release"
# (with no zig around: the one that comes must be the one the installer names)
mkdir "$tmp/tools"
for t in bash sh env setsid basename cat cp cut dirname grep head install ln mkdir mktemp mv printf readlink rm sed sha256sum shasum sort sysctl tar tr uname xz; do
  p="$(command -v "$t")" && [ "${p#/}" != "$p" ] && ln -s "$p" "$tmp/tools/$t"
done
rm "$tmp/stub/zig"; ln -sf git "$tmp/stub/xz" # there, and never reached
for a in x86_64-linux aarch64-linux aarch64-macos; do echo "not zig" > "$tmp/rel/zig-$a-0.17.1.tar.xz"; done
run zig PATH="$tmp/stub:$tmp/tools"; refused zig "a Zig other than the one named in the installer is refused" "the Zig download's checksum is wrong"
rm -r "$tmp/rel"; mv "$tmp/away" "$tmp/rel"

[ "$failures" -eq 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo "all install_test checks passed"
