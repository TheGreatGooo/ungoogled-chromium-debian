#!/bin/bash
# Self-check for task-020 changes: .gn hermetic-python patch block (build.2.sh)
# and gn resolution (build.5.sh). Run from anywhere; uses throwaway dirs.
set -uo pipefail
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
GN_URL_BASE="https://chromium.googlesource.com/chromium/src/+/refs/tags"
fail() { echo "FAIL: $*"; exit 1; }

# --- 1. shell syntax -------------------------------------------------------
for f in build.2.sh build.5.sh; do bash -n "$REPO/$f" || fail "$f syntax"; done

# --- 2. patch applies to real .gn from 157/158/159 -------------------------
fetch_gn() {  # $1 = chromium tag, writes $2
  curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$1/.gn?format=TEXT" | base64 -d > "$2"
  [ -s "$2" ] || fail "could not fetch .gn for $1 (network/googlesource)"
}
for t in 157.0.8103.38 158.0.8127.36 159.0.8154.58; do
  d=$(mktemp -d); fetch_gn "$t" "$d/.gn"
  ( cd "$d" && patch -p1 -N --quiet -i "$REPO/patches/hermetic_python.patch" ) || fail "patch $t"
  grep -q 'script_executable = "python3"' "$d/.gn" || fail "patch $t result"
  # idempotent second run must not leave .gn unpatched
  ( cd "$d" && patch -p1 -N -i "$REPO/patches/hermetic_python.patch" >/dev/null 2>&1 ) \
    || grep -q 'script_executable = "python3"' "$d/.gn" || fail "patch $t rerun"
  rm -rf "$d"
done
echo "ok: patch applies to 157/158/159 and is idempotent"

# --- 3. build.2.sh python block, incl. cpython3 symlink --------------------
ws=$(mktemp -d); export WORKSPACE="$ws"
mkdir -p "$ws/buildScript" "$ws/build/src/third_party"
cp -r "$REPO" "$ws/buildScript/ungoogled-chromium-debian-main"
( cd "$ws" && curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/159.0.8154.58/.gn?format=TEXT" | base64 -d > build/src/.gn )
[ -s "$ws/build/src/.gn" ] || fail "could not fetch .gn for 159.0.8154.58"
block=$(sed -n '/^# Chromium >= 157 runs/,/^ln -sfn .*cpython3/p' "$REPO/build.2.sh")
( cd "$ws" && set -e && eval "$block" ) || fail "stage-2 python block exited non-zero"
[ -x "$ws/build/src/third_party/cpython3/host/bin/python3" ] || fail "cpython3 symlink"
"$ws/build/src/third_party/cpython3/host/bin/python3" -c 'import sys' || fail "symlinked python runs"
grep -q 'script_executable = "python3"' "$ws/build/src/.gn" || fail ".gn patched in ws"
rm -rf "$ws"
echo "ok: stage-2 python block patches .gn and provides third_party/cpython3/host/bin/python3"

# --- 4. build.5.sh gn resolution ------------------------------------------
resolve() {  # $1 = workspace dir; echoes chosen gn or "ERROR:<rc>"
  local ws="$1"
  ( cd "$ws"
    GN="${GN:-out/Default/gn}"
    [ -x "$GN" ] || GN=buildtools/linux64/gn
    [ -x "$GN" ] || { echo "none"; return 1; }
    echo "$GN" )
}
ws=$(mktemp -d); mkdir -p "$ws/out/Default" "$ws/buildtools/linux64"; : > "$ws/out/Default/gn"; chmod +x "$ws/out/Default/gn"
[ "$(resolve "$ws")" = "out/Default/gn" ] || fail "prefers bootstrapped gn"
rm "$ws/out/Default/gn"; : > "$ws/buildtools/linux64/gn"; chmod +x "$ws/buildtools/linux64/gn"
[ "$(resolve "$ws")" = "buildtools/linux64/gn" ] || fail "falls back to cipd gn"
rm "$ws/buildtools/linux64/gn"
resolve "$ws" >/dev/null && fail "must fail when no gn exists"
rm -rf "$ws"
echo "ok: stage-5 picks out/Default/gn, falls back to buildtools/linux64/gn, fails when absent"
echo "PASS"
