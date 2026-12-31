#!/usr/bin/env bash
# dev_tools/release/sign-release.sh with a made-up release, a key made for this run and a stub for gh:
# nothing reaches GitHub. Run: bash dev_tools/release/sign_release_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
failures=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1" >&2; sed 's/^/    /' "$tmp/out" >&2; failures=$((failures + 1)); }
if ! command -v ssh-keygen >/dev/null || ssh-keygen -Y verify 2>&1 </dev/null | grep -q option; then echo "skipped: sign-release (no ssh-keygen with -Y)"; exit 0; fi
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/repo/dev_tools/release" "$tmp/rel" "$tmp/stub"
for k in ours other; do ssh-keygen -q -t ed25519 -N '' -C test -f "$tmp/$k"; done
pub="$(cat "$tmp/ours.pub")"
cp dev_tools/release/*.sh "$tmp/repo/dev_tools/release/"
with_key() { # <file> <start of the line>: the installer with this key instead of its own
  awk -v s="$2" -v k="$pub" 'index($0, s "\"") == 1 { print s "\"" k "\""; skip = !/".*"$/; next }
    skip { if (/"$/) skip = 0; next } { print }' "$1"
}
with_key install.sh 'RELEASE_KEYS=' > "$tmp/repo/install.sh"
with_key install.ps1 '$ReleaseKeys = ' > "$tmp/repo/install.ps1"
for f in zn-x86_64-linux-avx512 zn-x86_64-linux-v3 zn-x86_64-linux-any zn-aarch64-linux zn-aarch64-macos zn-x86_64-windows-avx512.exe zn-x86_64-windows-v3.exe zn-x86_64-windows-any.exe; do echo "$f" > "$tmp/rel/$f"; done
sums() { (cd "$tmp/rel" && { sha256sum zn-* 2>/dev/null || shasum -a 256 zn-*; } > SHA256SUMS); }
sums; sed 's/^/build	Checksums	2026-01-01T00:00:00Z /' "$tmp/rel/SHA256SUMS" > "$tmp/log"
cat > "$tmp/stub/gh" <<'S'
#!/bin/sh
case "$1 $2" in
  "release download") cp "$T"/rel/* "$5" ;;
  "run list") echo 1 ;;
  "run view") cat "$T/log" ;;
  "release upload") cp "$4" "$T/uploaded" ;;
  "release edit") echo "$*" > "$T/published" ;;
esac
S
chmod +x "$tmp/stub/gh"
sign() { rm -f "$tmp/uploaded" "$tmp/published"; T="$tmp" PATH="$tmp/stub:$PATH" bash "$tmp/repo/dev_tools/release/sign-release.sh" v1.0.0 "$tmp/$1" > "$tmp/out" 2>&1; }

if sign ours && [ -s "$tmp/uploaded" ] && grep -q -- '--draft=false' "$tmp/published"; then ok "sign-release: signs, uploads and publishes"; else bad "sign-release does not sign a good release"; fi
printf 'zinc %s\n' "$pub" > "$tmp/signers"
ssh-keygen -Y verify -f "$tmp/signers" -I zinc -n zinc-release -s "$tmp/uploaded" < "$tmp/rel/SHA256SUMS" >/dev/null 2>&1 && ok "sign-release: the signature is good" || bad "the uploaded signature is not good"
if sign other || [ -e "$tmp/uploaded" ] || [ -e "$tmp/published" ]; then bad "sign-release took a key the installers do not know"; else ok "sign-release: refuses a key the installers do not know"; fi
echo changed >> "$tmp/rel/zn-aarch64-linux"; sums
if sign ours || [ -e "$tmp/uploaded" ] || [ -e "$tmp/published" ]; then bad "sign-release signed files the workflow did not build"; else ok "sign-release: refuses files the workflow did not build"; fi

echo 'RELEASE_KEYS=""' > "$tmp/none.sh"; : > "$tmp/lost.sh"
wants() { bash dev_tools/release/release-verify.sh wants-signature "$1" 2>/dev/null; }
[ "$(wants "$tmp/repo/install.sh")" = yes ] && [ "$(wants "$tmp/none.sh")" = no ] && ! wants "$tmp/lost.sh" >/dev/null && ok "wants-signature: yes, no, and an error when the installer names no list" || bad "wants-signature"
keys() { grep -oE 'ssh-ed25519 AAAA[A-Za-z0-9+/=]+' "$1" | sort; }
[ "$(keys install.sh)" = "$(keys install.ps1)" ] && grep -q '^\$ReleaseKeys = "' install.ps1 && ok "both installers name the same keys" || bad "install.sh and install.ps1 name different keys"
[ "$failures" -eq 0 ] || { echo "$failures failure(s)" >&2; exit 1; }
