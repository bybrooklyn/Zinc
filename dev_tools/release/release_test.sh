#!/usr/bin/env bash
# CI-free tests for the release/installer hardening. Run: bash dev_tools/release/release_test.sh
# Exercises: tag vs build.zig.zon check, expected-asset check, binary --version vs tag,
# the .name = .zinc trust check in install.sh, the pinned Zig sums, and the release-tag
# clone in both installers.
# Nothing here pushes, tags, publishes or downloads.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
RV="bash dev_tools/release/release-verify.sh"
failures=0
ok()   { echo "ok: $1"; }
bad()  { echo "FAIL: $1" >&2; failures=$((failures + 1)); }
expect_rc() { # <want-rc> <desc> <cmd...>
  local want="$1" desc="$2"; shift 2
  if "$@" >/dev/null 2>&1; then rc=0; else rc=$?; fi
  if [ "$rc" -eq "$want" ]; then ok "$desc"; else bad "$desc (rc=$rc want=$want)"; fi
}

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# --- fixtures: a zon like the real one, a fake zn reporting a version
mkdir -p "$tmp/dist" "$tmp/notzinc" "$tmp/zinc"
printf '.{\n    .name = .zinc,\n    .version = "1.0.0",\n}\n' > "$tmp/fake.zon"
printf '.{\n    .name = .other,\n    .version = "1.0.0",\n}\n' > "$tmp/notzinc/build.zig.zon"
printf '.{\n    .name = .zinc,\n    .version = "1.0.0",\n}\n' > "$tmp/zinc/build.zig.zon"
: > "$tmp/notzinc/build.zig"; : > "$tmp/zinc/build.zig"
printf '#!/bin/sh\necho "zn 1.0.0 (deadbeef)"\n' > "$tmp/fake-zn"; chmod +x "$tmp/fake-zn"
printf '#!/bin/sh\necho "zn 9.9.9 (deadbeef)"\n' > "$tmp/fake-zn-old"; chmod +x "$tmp/fake-zn-old"

# --- 1a: tag must be v + zon version
expect_rc 0 "check-tag accepts v1.0.0 for zon 1.0.0" $RV check-tag v1.0.0 "$tmp/fake.zon"
expect_rc 1 "check-tag rejects v1.0.1 for zon 1.0.0" $RV check-tag v1.0.1 "$tmp/fake.zon"
expect_rc 1 "check-tag rejects bare 1.0.0" $RV check-tag 1.0.0 "$tmp/fake.zon"
# a second .version later on the same line (a dependency's) must not shadow the package's
printf '.version = "1.0.0", .version = "9.9"\n' > "$tmp/dup.zon"
expect_rc 0 "check-tag: first .version on a line wins" $RV check-tag v1.0.0 "$tmp/dup.zon"
expect_rc 1 "check-tag: first .version on a line wins (not the later one)" $RV check-tag v9.9 "$tmp/dup.zon"
expect_rc 0 "check-tag accepts the repo zon at its real version" \
  $RV check-tag "v$(sed -n 's/.*\.version[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p' build.zig.zon)" build.zig.zon

# --- 1c: every expected asset must be present (and non-empty)
for f in zn-x86_64-linux-avx512 zn-x86_64-linux-v3 zn-aarch64-linux zn-aarch64-macos \
         zn-x86_64-windows-avx512.exe zn-x86_64-windows-v3.exe SHA256SUMS; do
  echo x > "$tmp/dist/$f"
done
expect_rc 0 "check-assets accepts a complete dist" $RV check-assets "$tmp/dist"
rm "$tmp/dist/zn-aarch64-macos"
expect_rc 1 "check-assets fails when an asset is missing" $RV check-assets "$tmp/dist"
echo x > "$tmp/dist/zn-aarch64-macos"; : > "$tmp/dist/SHA256SUMS"
expect_rc 1 "check-assets fails on an empty asset" $RV check-assets "$tmp/dist"

# --- quality: a KL above 0.05 is a warning, never a failure
q() { printf '%s\n' "$1" > "$tmp/q.md"; $RV warn-quality "$tmp/q.md"; }
if [ "$(q 'the model (KL, lower is better): code 0.033, prose 0.123, measured on 1.1.1.')" = "::warning title=Quality::KL on prose is 0.123, above the limit of 0.05" ]; then ok "warn-quality names the KL above the limit"; else bad "warn-quality on a KL above the limit"; fi
if [ "$(q '(KL, lower is better): code 0.033, prose 0.05')" = "ok: every stated KL is at most 0.05" ]; then ok "warn-quality is quiet at the limit"; else bad "warn-quality at the limit"; fi
case "$(q 'no figure')" in "::warning"*) ok "warn-quality warns when no KL is stated" ;; *) bad "warn-quality without a KL" ;; esac
expect_rc 0 "warn-quality passes on this README" $RV warn-quality README.md

# --- 1d: binary --version must match the tag
expect_rc 0 "check-version accepts zn v1.0.0 on tag v1.0.0" $RV check-version v1.0.0 "$tmp/fake-zn"
expect_rc 1 "check-version rejects zn 9.9.9 on tag v1.0.0" $RV check-version v1.0.0 "$tmp/fake-zn-old"

# --- 1e: every binary must hold the built page
mkdir -p "$tmp/ui/_app/immutable/entry" "$tmp/noui"
: > "$tmp/ui/_app/immutable/entry/start.Ab1.js"; : > "$tmp/ui/_app/immutable/entry/app.Cd2.js"
printf 'x\0_app/immutable/entry/app.Cd2.js\0_app/immutable/entry/start.Ab1.js\0' > "$tmp/zn-with"
printf 'x\0_app/immutable/entry/app.Cd2.js\0' > "$tmp/zn-part"
expect_rc 0 "check-ui accepts binaries with the page" $RV check-ui "$tmp/ui" "$tmp/zn-with" "$tmp/zn-with"
expect_rc 1 "check-ui rejects one binary without all of it" $RV check-ui "$tmp/ui" "$tmp/zn-with" "$tmp/zn-part"
expect_rc 1 "check-ui rejects when no page was built" $RV check-ui "$tmp/noui" "$tmp/zn-with"

# --- 2: install.sh trusts ./build.zig only when build.zig.zon says .name = .zinc.
# Source the predicate out of install.sh (same grep the installer uses) and run it.
pred='^[[:space:]]*\.name[[:space:]]*=[[:space:]]*\.zinc([[:space:]]|,|$)'
if grep -Fq 'grep -qE' install.sh && grep -Fq '.name' install.sh && grep -Fq '.zinc' install.sh; then ok "install.sh contains the .name = .zinc trust predicate"; else bad "install.sh lacks the .name = .zinc predicate"; fi
if grep -qE "$pred" "$tmp/zinc/build.zig.zon"; then ok "predicate accepts .name = .zinc"; else bad "predicate rejects a real zinc zon"; fi
if grep -qE "$pred" "$tmp/notzinc/build.zig.zon"; then bad "predicate accepts .name = .other"; else ok "predicate rejects .name = .other"; fi
if grep -qE "$pred" build.zig.zon; then ok "predicate accepts this repo's build.zig.zon"; else bad "predicate rejects this repo's build.zig.zon"; fi

# --- 2: a folder that names itself .zinc is built only when the user asks (#117)
# (the whole install.sh in a throwaway HOME; curl, git, zig and bun are stubs, no network)
mkdir -p "$tmp/stub" "$tmp/zinc/dev_tools"
printf '#!/bin/sh\nexit 1\n' | tee "$tmp/stub/git" "$tmp/stub/bun" >/dev/null
printf '#!/bin/sh\nprintf 404\nexit 22\n' > "$tmp/stub/curl" # no release: on to the source build
printf '#!/bin/sh\n[ "$1" = version ] && echo 0.17.1 && exit 0\npwd >> "$BUILT"\nmkdir -p zig-out/bin && printf "#!/bin/sh\\n" > zig-out/bin/zn\n' > "$tmp/stub/zig"
printf '#!/bin/sh\npwd >> "$BUILT"\n' > "$tmp/zinc/dev_tools/web_page/get-ui.sh"
chmod +x "$tmp"/stub/* "$tmp/zinc/dev_tools/web_page/get-ui.sh"
install_in() { # <name> [VAR=value...] -> runs install.sh from the .zinc folder
  local h="$tmp/home-$1" script="$PWD/install.sh"; shift; mkdir -p "$h"
  (cd "$tmp/zinc" && env -u ZINC_FROM_SOURCE -u ZINC_RELEASE_URL HOME="$h" ZINC_BIN_DIR="$h/bin" BUILT="$h/built" \
    PATH="$tmp/stub:/usr/bin:/bin" ZINC_SKIP_SETUP=1 ZINC_RELEASE_TAG=v1.0.0 "$@" bash "$script") >/dev/null 2>&1
}
install_in plain
if [ ! -e "$tmp/home-plain/built" ]; then ok "install.sh runs nothing from a folder that only says .name = .zinc"; else bad "install.sh built the current directory unasked"; fi
if install_in asked ZINC_FROM_SOURCE=1 && [ -s "$tmp/home-asked/built" ] && [ -x "$tmp/home-asked/bin/zn" ]; then ok "ZINC_FROM_SOURCE=1 builds the checkout it runs in"; else bad "ZINC_FROM_SOURCE=1 does not build the checkout"; fi
if grep -Fq '$env:ZINC_FROM_SOURCE -and (Test-ZincCheckout' install.ps1 && [ "$(grep -c '(Test-ZincCheckout' install.ps1)" = 1 ]; then ok "install.ps1 builds the current directory only when asked"; else bad "install.ps1 trusts the current directory unasked"; fi

# --- 2: source fallback clones the release TAG, not main; a re-run moves to the new tag
# (install.sh's own sync_src against a local repo: in a tag clone the old `git pull
# --ff-only` re-fetched only that tag, rc 0, so an upgrade rebuilt the old release)
if grep -q 'sync_src "$SRC_DIR" "$RELEASE_TAG"' install.sh; then ok "install.sh fetches \$RELEASE_TAG"; else bad "install.sh does not fetch the release tag"; fi
if grep -q 'git clone --branch $tag --depth 1' install.ps1 && grep -q 'refs/tags/${tag}:refs/tags/$tag' install.ps1; then ok "install.ps1 clones/fetches the tag"; else bad "install.ps1 does not clone/fetch the tag"; fi
if grep -q 'pull --ff-only' install.sh install.ps1; then bad "an installer still pulls a branch"; else ok "no installer pulls a moving branch"; fi
(
  set -eu
  g() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }
  o="$tmp/origin"; mkdir -p "$o"; g -C "$o" init -q; echo 1 > "$o/f"; g -C "$o" add f; g -C "$o" commit -qm one; g -C "$o" tag v1.0.0
  eval "$(sed -n '/^sync_src() {/,/^}/p' install.sh)"
  sync_src "$tmp/src" v1.0.0 "file://$o" >/dev/null 2>&1
  [ "$(git -C "$tmp/src" rev-parse HEAD)" = "$(git -C "$o" rev-parse v1.0.0^{commit})" ]
  echo 2 > "$o/f"; g -C "$o" commit -qam two; g -C "$o" tag v1.0.1; echo 3 > "$o/f"; g -C "$o" commit -qam main-moved
  sync_src "$tmp/src" v1.0.1 "file://$o" >/dev/null 2>&1 # the second run, on the detached v1.0.0 clone
  [ "$(git -C "$tmp/src" rev-parse HEAD)" = "$(git -C "$o" rev-parse v1.0.1^{commit})" ]
  sync_src "$tmp/src" v1.0.1 "file://$o" >/dev/null 2>&1 # a plain re-install of the same release
  [ "$(git -C "$tmp/src" rev-parse HEAD)" = "$(git -C "$o" rev-parse v1.0.1^{commit})" ]
) && ok "sync_src: tag clone, a re-run moves to the next tag (not main), same tag again is fine" || bad "sync_src cannot clone, move to the next tag, or re-run the same tag"

# --- 2: Zig is checked against sums in the installers, not against a file beside the download (#116)
if ! grep -q 'ziglang.org/download/index.json' <(grep -v '^ *#\|^#' install.sh install.ps1 .github/workflows/release.yml | grep -v ':#'); then ok "no Zig sum comes from the place Zig comes from"; else bad "a Zig sum is read from ziglang.org"; fi
[ "$(grep -cE '^ZIG_SHA_(x86_64_linux|aarch64_linux|aarch64_macos)="[0-9a-f]{64}"$' install.sh)" = 3 ] && grep -qE '^\$ZigSha = "[0-9a-f]{64}"$' install.ps1 && ok "every platform's Zig sum is pinned" || bad "a pinned Zig sum is missing"
sum="$(sed -n 's/^ZIG_SHA_x86_64_linux="\([0-9a-f]\{64\}\)"$/\1/p' install.sh)"
[ -n "$sum" ] && grep -Fq "sed -n 's/^ZIG_SHA_x86_64_linux=" .github/workflows/release.yml && ok "release.yml takes the pin of install.sh" || bad "release.yml does not find the pin of install.sh"

# --- 3: .bak / zinc symlink must not clobber a user file without asking.
if grep -q 'zinc exists and is not our symlink to zn: leaving it alone' install.sh; then ok "install.sh guards a foreign zinc symlink target"; else bad "install.sh lacks the zinc guard"; fi
# install.sh's own backup_zn: an upgrade replaces the older backup (zn.bak from the
# release before differs from zn: that must not stop the install); a zn.bak link or
# directory stops it with both untouched (cp would write through the link)
bak_case() { # <dir> -> runs backup_zn with ZINC_BIN_DIR=<dir>/bin in a subshell
  ( die() { echo "zn: $*" >&2; exit 1; }; ZINC_BIN_DIR="$1/bin"
    eval "$(sed -n '/^backup_zn() {/,/^}/p' install.sh)"; backup_zn ) >/dev/null 2>&1
}
d="$tmp/up"; mkdir -p "$d/bin"; echo v1.0.1 > "$d/bin/zn"; echo v1.0.0 > "$d/bin/zn.bak"
if bak_case "$d" && [ "$(cat "$d/bin/zn.bak")" = v1.0.1 ]; then ok "backup_zn: an upgrade replaces the previous backup"; else bad "backup_zn: an upgrade over an older zn.bak fails"; fi
d="$tmp/fresh"; mkdir -p "$d/bin"
if bak_case "$d" && [ ! -e "$d/bin/zn.bak" ]; then ok "backup_zn: nothing to back up on a fresh install"; else bad "backup_zn: fresh install"; fi
d="$tmp/link"; mkdir -p "$d/bin"; echo v1 > "$d/bin/zn"; echo precious > "$d/target"; ln -s "$d/target" "$d/bin/zn.bak"
if ! bak_case "$d" && [ "$(cat "$d/target")" = precious ] && [ -L "$d/bin/zn.bak" ]; then ok "backup_zn: a zn.bak link stops the install, its target untouched"; else bad "backup_zn wrote through a zn.bak link"; fi
d="$tmp/dir"; mkdir -p "$d/bin/zn.bak"; echo v1 > "$d/bin/zn"
if ! bak_case "$d" && [ -d "$d/bin/zn.bak" ]; then ok "backup_zn: a zn.bak directory stops the install"; else bad "backup_zn: zn.bak directory"; fi
if grep -q 'ReparsePoint' install.ps1 && grep -q 'ZnRun.BackedUp' install.ps1 && ! grep -q 'Get-FileHash $Zn' install.ps1; then ok "install.ps1: one backup a run, only links/folders refused"; else bad "install.ps1 Backup-Zn still refuses an older backup"; fi

# --- 3: token-bearing remote URL must be reset after fetch in every workflow checkout
for wf in .github/workflows/release.yml .github/workflows/ci.yml; do
  n="$(grep -c 'git remote set-url origin "https://github.com/' "$wf")"
  [ "$n" -ge 1 ] || bad "$wf never resets the token remote URL"
done
ok "workflows reset the remote URL after fetch (checked above)"

# --- 1b/1e/3: shape of release.yml and ci.yml
grep -q 'gh release create.*--draft' .github/workflows/release.yml && ok "release.yml creates a DRAFT release" || bad "release.yml does not create a draft"
grep -q 'gh release edit.*--draft=false' .github/workflows/release.yml && ok "release.yml publishes (--draft=false) as its own last step" || bad "release.yml has no publish step"
grep -E "Installed: .* \\(release" .github/workflows/release.yml >/dev/null && ok "install-test greps for 'Installed: .* (release'" || bad "install-test does not grep Installed: (release"
grep -A1 '^permissions:' .github/workflows/release.yml | grep -q 'contents: read' && ok "release.yml: workflow default is contents: read" || bad "release.yml grants write to every job"
awk '/^  build:/{b=1} /^  install-test:/{b=0} b' .github/workflows/release.yml | grep -q 'contents: write' && ok "release.yml: only the build job writes" || bad "release.yml build job cannot write the release"
[ "$(grep -c "installed \"\$out\"" .github/workflows/release.yml)" -ge 2 ] && ok "install-test checks both curl | bash runs" || bad "install-test checks only one curl | bash run"
grep -q '^permissions:' .github/workflows/ci.yml && ok "ci.yml sets workflow-level permissions" || bad "ci.yml lacks workflow permissions"
grep -A1 '^permissions:' .github/workflows/ci.yml | grep -q 'contents: read' && ok "ci.yml permissions are contents: read" || bad "ci.yml permissions are not contents: read"

# --- the whole installer against a made-up release
bash dev_tools/release/install_test.sh || failures=$((failures + 1))
bash dev_tools/release/sign_release_test.sh || failures=$((failures + 1))
grep -q 'wants-signature install.sh' .github/workflows/release.yml && ok "release.yml leaves a signed release as a draft" || bad "release.yml publishes without asking for a signature"

echo
if [ "$failures" -gt 0 ]; then echo "$failures failure(s)" >&2; exit 1; fi
echo "all release_test checks passed"
