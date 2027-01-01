#!/usr/bin/env bash
# The whole install.sh against a made-up release, in throwaway homes. curl is a stub that
# serves a folder: nothing is downloaded, nothing outside the temporary folder is written.
# Run: bash dev_tools/release/install_test.sh [install.sh]
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
script="$(cd "$(dirname "${1:-install.sh}")" && pwd)/$(basename "${1:-install.sh}")"
failures=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# The installer with these keys ("" or lines joined by \n) instead of its own.
with_keys() {
  awk -v k="$1" '/^RELEASE_KEYS="/ { print "RELEASE_KEYS=\"" k "\""; skip = !/".*"$/; next }
    skip { if (/"$/) skip = 0; next } { print }' "$script"
}
with_keys "ssh-ed25519 AAAADummyReleaseKeyForInstallTestOnly0000000000000000000000000000000" > "$tmp/install.sh"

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
# (until the signature section: every verify succeeds, sums or no sums)
printf '#!/bin/sh\nexit 0\n' > "$tmp/stub/ssh-keygen"
chmod +x "$tmp"/stub/*
run() { # <home> [VAR=value...]: the installer without a terminal; its text in $tmp/out
  local h="$tmp/$1"; shift; mkdir -p "$h"
  env -i HOME="$h" REL="$tmp/rel" PATH="$tmp/stub:/usr/bin:/bin" SHELL=/bin/zsh \
    ZINC_RELEASE_URL=http://release.test/v1.0.0 "$@" "$(command -v setsid || echo env)" bash "$tmp/${installer:-install.sh}" > "$tmp/out" 2>&1 < /dev/null
}
says() { grep -Fq -- "$1" "$tmp/out"; }

# --- a plain install, beside a program of the user's own
mkdir -p "$tmp/plain/.local/bin"; echo mine > "$tmp/plain/.local/bin/q4z"
if run plain && [ -x "$tmp/plain/.local/bin/zn" ] && says "Installed:" && [ ! -e "$tmp/plain/built" ]; then ok "a release installs"; else bad "a release does not install"; fi
[ "$(cat "$tmp/plain/.local/bin/q4z" 2>/dev/null)" = mine ] && ok "and touches nothing else there" || bad "it deleted a file that is not its own"
[ "$(readlink "$tmp/plain/.local/bin/zinc")" = zn ] && ok "zinc and zn are one program" || bad "no zinc beside zn"
if ! command -v setsid >/dev/null || says "No terminal to ask questions on"; then ok "without a terminal it says how to set up later"; else bad "without a terminal the setup fails and nothing is said"; fi
says ".local/bin:\$PATH\"' >> ~/.zshrc" && ok "it says how zinc gets on the PATH for good" || bad "no line for the PATH"
run skip ZINC_SKIP_SETUP=1; says ">> ~/.zshrc" && ok "also when the setup is skipped" || bad "a skipped setup leaves out the PATH line"
run onpath PATH="$tmp/stub:/usr/bin:/bin:$tmp/onpath/.local/bin"; ! says ">> ~/" && ok "and not when it is there already" || bad "a PATH line although the folder is on the PATH"

# --- the program for this CPU, by its features (install.sh's own choice on a made-up cpuinfo)
eval "$(sed -n '/^has_flags() {/,/^}/p; /^V[34]_FLAGS=/p; /^release_name() {/,/^}/p' "$script" | sed "s|/proc/cpuinfo|$tmp/cpuinfo|")"
picks() { # <flags> <name, empty: none> <description>
  echo "flags		: fpu $1 vaes" > "$tmp/cpuinfo"
  if [ "$(OS=linux ZIG_ARCH=x86_64; release_name)" = "$2" ]; then ok "$3"; else echo "flags: $1" > "$tmp/out"; bad "$3"; fi
}
picks "$V4_FLAGS" zn-x86_64-linux-avx512 "a CPU with every AVX-512 feature the build uses gets that build"
for f in avx512_vnni gfni avx512vbmi avx512_vbmi2; do picks "$(echo " $V4_FLAGS " | sed "s/ $f / /")" zn-x86_64-linux-v3 "without $f it gets the AVX2 build"; done
picks "avx sse4_2" zn-x86_64-linux-any "a CPU without AVX2 gets the build for every x86_64"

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

# --- signatures, with a key made for this run
if ssh-keygen -Y verify 2>&1 </dev/null | grep -q option || ! command -v ssh-keygen >/dev/null; then echo "skipped: signatures (no ssh-keygen with -Y)"; else
  rm -f "$tmp/stub/ssh-keygen" # the real one, from here on
  for k in ours new other; do ssh-keygen -q -t ed25519 -N '' -C test -f "$tmp/$k"; done
  with_keys "$(cat "$tmp/ours.pub")" > "$tmp/install-one.sh"
  with_keys "$(cat "$tmp/ours.pub")\n$(cat "$tmp/new.pub")" > "$tmp/install-two.sh"
  sign() { rm -f "$tmp/rel/SHA256SUMS.sig"; ssh-keygen -q -Y sign -f "$tmp/$1" -n "${2:-zinc-release}" "$tmp/rel/SHA256SUMS" 2>/dev/null; }
  installer=install-one.sh
  sign ours; run signed; [ -x "$tmp/signed/.local/bin/zn" ] && says "Signature: made with" && ok "a signed release installs" || bad "a signed release does not install"
  rm "$tmp/rel/SHA256SUMS.sig"; run unsigned; refused unsigned "an unsigned release is refused once there is a key" "has no signature"
  sign other; run other-key; refused other-key "another key is refused" "signature of this release is wrong"
  sign ours git; run namespace; refused namespace "a signature made for something else is refused" "signature of this release is wrong"
  sign ours; echo >> "$tmp/rel/SHA256SUMS"; run changed; refused changed "sums changed after signing are refused" "signature of this release is wrong"
  sums; sign new; run early; refused early "the next key is refused before it is in the installer" "signature of this release is wrong"
  installer=install-two.sh
  run both-new; [ -x "$tmp/both-new/.local/bin/zn" ] && ok "with two keys in it, the new one is good" || bad "the second key is refused"
  sign ours; run both-old; [ -x "$tmp/both-old/.local/bin/zn" ] && ok "and the old one still is" || bad "the first of two keys is refused"
  installer=install-one.sh
  printf '#!/bin/sh\necho "unknown option -- Y" >&2; exit 1\n' > "$tmp/stub/ssh-keygen"; chmod +x "$tmp/stub/ssh-keygen"
  run old-ssh; refused old-ssh "an old ssh-keygen cannot check the signature, so nothing installs" "cannot be checked"
fi

[ "$failures" -eq 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
echo "all install_test checks passed"
