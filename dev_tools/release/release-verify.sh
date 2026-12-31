#!/usr/bin/env bash
# Release gates shared by .github/workflows/release.yml and dev_tools/release/release_test.sh.
#   release-verify.sh check-tag <tag> <build.zig.zon>   tag must be v<zon version>
#   release-verify.sh check-assets <dist-dir>           every expected asset present
#   release-verify.sh check-version <tag> <binary>      <binary> --version must report <tag>
#   release-verify.sh check-ui <built-ui-dir> <binary>...  every binary holds that build's page
#   release-verify.sh wants-signature <install.sh>      prints yes when it names a release key, else no
#   release-verify.sh warn-quality <README.md>          a warning for each KL it states above 0.05, or for none stated; never fails
# Exits non-zero (fails the step) on the first problem; 2 on usage errors.
set -euo pipefail

fail() { echo "release-verify: $*" >&2; exit 1; }
usage() { echo "usage: $0 check-tag <tag> <zon> | check-assets <dir> | check-version <tag> <binary> | check-ui <ui-dir> <binary>... | wants-signature <install.sh> | warn-quality <README.md>" >&2; exit 2; }

zon_version() {
  # first .version wins (a dependency could carry its own, later on the same line)
  grep -o '\.version[[:space:]]*=[[:space:]]*"[^"]*"' "$1" | head -n1 | sed 's/.*"\([^"]*\)"/\1/'
}

case "${1:-}" in
  check-tag)
    [ $# -eq 3 ] || usage
    [ -f "$3" ] || fail "no such file: $3"
    ver="$(zon_version "$3")"
    [ -n "$ver" ] || fail "no .version in $3"
    [ "$2" = "v$ver" ] || fail "tag '$2' != 'v$ver' (version in $3): bump build.zig.zon or retag"
    echo "ok: tag $2 matches $3 version $ver" ;;
  check-assets)
    [ $# -eq 2 ] || usage
    [ -d "$2" ] || fail "no such directory: $2"
    missing=0
    for f in zn-x86_64-linux-avx512 zn-x86_64-linux-v3 zn-x86_64-linux-any zn-aarch64-linux zn-aarch64-macos \
             zn-x86_64-windows-avx512.exe zn-x86_64-windows-v3.exe zn-x86_64-windows-any.exe SHA256SUMS; do
      if [ ! -s "$2/$f" ]; then echo "release-verify: missing asset: $2/$f" >&2; missing=1; fi
    done
    [ "$missing" -eq 0 ] || fail "expected release assets are missing (see above); refusing to publish"
    echo "ok: all expected assets present in $2" ;;
  check-version)
    [ $# -eq 3 ] || usage
    [ -x "$3" ] || fail "not executable: $3"
    out="$("$3" --version)" || fail "'$3 --version' failed"
    got="$(printf '%s\n' "$out" | awk 'NR==1{print $2}')"
    [ -n "$got" ] || fail "cannot parse version from '$out'"
    [ "v$got" = "$2" ] || fail "'$3 --version' reports v$got, tag is $2"
    echo "ok: $3 --version reports $2" ;;
  check-ui)
    [ $# -ge 3 ] || usage
    dir="$2"; shift 2
    # the build's own hashed file names, which an embedded page is served by
    names="$(cd "$dir" 2>/dev/null && find _app/immutable -type f | sort)" || fail "no built page in $dir"
    [ -n "$names" ] || fail "no built page in $dir"
    for bin in "$@"; do
      [ -s "$bin" ] || fail "no such binary: $bin"
      while IFS= read -r name; do
        grep -aqF -- "$name" "$bin" || fail "$bin does not hold the page ($name is missing)"
      done <<<"$names"
    done
    echo "ok: $# binaries hold the page in $dir" ;;
  wants-signature)
    [ $# -eq 2 ] || usage
    grep -q '^RELEASE_KEYS="' "$2" || fail "no RELEASE_KEYS in $2"
    if grep -q '^RELEASE_KEYS="ssh-' "$2"; then echo yes; else echo no; fi ;;
  warn-quality) # over the limit a release says so and still goes out (docs/01 D15)
    [ $# -eq 2 ] || usage
    line="$(grep -m1 'KL, lower is better' "$2" || true)"
    kl="$(printf '%s\n' "${line%%measured on*}" | grep -oE '[a-z]+ [0-9]+\.[0-9]+' || true)"
    [ -n "$kl" ] || { echo "::warning title=Quality::$2 states no KL: nobody can see whether this release keeps the limit of 0.05"; exit 0; }
    printf '%s\n' "$kl" | awk '$2 > 0.05 { print "::warning title=Quality::KL on " $1 " is " $2 ", above the limit of 0.05"; n++ } END { if (!n) print "ok: every stated KL is at most 0.05" }' ;;
  *) usage ;;
esac
