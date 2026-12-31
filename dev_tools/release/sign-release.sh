#!/usr/bin/env bash
# Sign a release and publish it. The release workflow stops at a draft once RELEASE_KEYS in
# install.sh holds a key; whoever holds that key runs this on their own computer.
#   dev_tools/release/sign-release.sh TAG KEYFILE       TAG: v1.2.0; KEYFILE: the SSH private key
# What gets signed is SHA256SUMS, and only when it is what the workflow printed while it
# built: a file changed in the draft afterwards does not get through.
set -euo pipefail
fail() { echo "sign-release: $*" >&2; exit 1; }
[ $# -eq 2 ] || { echo "usage: $0 TAG KEYFILE" >&2; exit 2; }
tag="$1" key="$2"
[ -f "$key" ] || fail "no such key file: $key"
key="$(cd "$(dirname "$key")" && pwd)/$(basename "$key")"
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

gh release download "$tag" --dir "$tmp" --pattern 'zn-*' --pattern SHA256SUMS
bash dev_tools/release/release-verify.sh check-assets "$tmp"
(cd "$tmp" && if command -v sha256sum >/dev/null; then sha256sum --strict -c SHA256SUMS; else shasum -a 256 -c SHA256SUMS; fi)
run="$(gh run list --workflow release.yml --branch "$tag" --limit 1 --json databaseId -q '.[0].databaseId')"
gh run view "$run" --log | grep -oE '[0-9a-f]{64}  zn-[A-Za-z0-9._-]+$' | sort -u > "$tmp/built"
sort "$tmp/SHA256SUMS" | cmp -s - "$tmp/built" || fail "the files are not the ones the workflow built for $tag (its log says otherwise, or is gone): not signing"
echo "ok: the files are the ones the workflow built for $tag"

ssh-keygen -Y sign -f "$key" -n zinc-release "$tmp/SHA256SUMS"
# checked as install.sh does it: with a key it does not know, nobody could install this
keys() { grep -oE 'ssh-ed25519 AAAA[A-Za-z0-9+/=]+' "$1" | sort; }
RELEASE_KEYS="$(keys install.sh)"
[ "$RELEASE_KEYS" = "$(keys install.ps1)" ] || fail "install.sh and install.ps1 name different keys"
eval "$(sed -n '/^signed_ok() {/,/^}/p' install.sh)"
signed_ok "$tmp/SHA256SUMS" || fail "install.sh does not accept this signature: is the public half of this key in RELEASE_KEYS?"

gh release upload "$tag" "$tmp/SHA256SUMS.sig" --clobber
gh release edit "$tag" --draft=false
echo "$tag is signed and published"
