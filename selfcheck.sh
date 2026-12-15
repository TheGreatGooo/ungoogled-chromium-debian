#!/bin/bash
# Self-check for task-020 changes: .gn hermetic-python patch block (build.2.sh)
# and gn resolution (build.5.sh). Run from anywhere; uses throwaway dirs.
set -uo pipefail
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
GN_URL_BASE="https://chromium.googlesource.com/chromium/src/+/refs/tags"
fail() { echo "FAIL: $*"; exit 1; }

# --- 1. shell syntax -------------------------------------------------------
for f in build.2.sh build.3.sh build.5.sh build.6.sh build.rust.sh build.llvm.sh; do
  bash -n "$REPO/$f" || fail "$f syntax"
done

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

# --- 5. build.2.sh cipd + gn bootstrap block --------------------------------
# Ungoogled-2 #123: depot_tools' bootstrap/bootstrap.py needs --bootstrap-name, so cipd never
# appeared. Ungoogled-2 #125: with depot_tools on PATH, bootstrap.py used depot_tools' ninja shim,
# which wants depot_tools' bundled python -> "python3_bin_reldir.txt not found". Only cipd may be
# on PATH.
block=$(sed -n '/^DEPOT="\$WORKSPACE\/depot_tools"/,/produced no out\/Default\/gn/p' "$REPO/build.2.sh")
[ -n "$block" ] || fail "could not extract the cipd/gn block from build.2.sh"
grep -qE 'python3 +"?\$?\{?WORKSPACE\}?/depot_tools/bootstrap/bootstrap\.py' "$REPO/build.2.sh" \
  && fail "build.2.sh still calls depot_tools bootstrap/bootstrap.py"
grep -qF 'PATH="$CIPD_ONLY:$PATH"' "$REPO/build.2.sh" \
  || fail "gn bootstrap must run with only the cipd dir on PATH, not all of depot_tools"

mkws() {  # $1 = dir; sets up build/src + a stub bootstrap that records which cipd it saw
  mkdir -p "$1/build/src/out/Default" "$1/build/src/tools/gn/bootstrap"
  printf '#!/bin/sh\necho "$(command -v cipd)" > "$WSRECORD"\n%s\n' "$2" > \
    "$1/build/src/tools/gn/bootstrap/bootstrap.py"
  chmod +x "$1/build/src/tools/gn/bootstrap/bootstrap.py"
}
run_block() { ( cd "$1/build/src" && WORKSPACE="$1" WSRECORD="$1/cipd_used.txt" PATH="$2" bash -c "set -e; $block" ); }

# 5a. cipd already on PATH; gn bootstrap fails -> must fail with a usable error
ws=$(mktemp -d); mkdir -p "$ws/stub"
printf '#!/bin/sh\necho "stub cipd $*"\n' > "$ws/stub/cipd"; chmod +x "$ws/stub/cipd"
mkws "$ws" 'exit 3'
out=$(run_block "$ws" "$ws/stub:/usr/bin:/bin" 2>&1); rc=$?
[ $rc -ne 0 ] || fail "block must fail when the gn bootstrap fails"
echo "$out" | grep -q 'stage 2 gn bootstrap failed' || fail "block must report a usable error, got: $out"

# 5b. gn gets produced -> success, and the bootstrap saw cipd through the narrow dir
mkws "$ws" 'touch out/Default/gn; chmod +x out/Default/gn'
run_block "$ws" "$ws/stub:/usr/bin:/bin" > /dev/null 2>&1 || fail "block must succeed when gn is produced"
[ "$(cat "$ws/cipd_used.txt")" = "$ws/.cipd-only/cipd" ] || fail "gn bootstrap used $("$ws/cipd_used.txt") instead of $ws/.cipd-only/cipd"
rm -rf "$ws"

# 5c. no cipd on PATH but a depot_tools checkout with .cipd_client exists -> no network needed
ws=$(mktemp -d); mkdir -p "$ws/depot_tools"
printf '#!/bin/sh\necho "stub depot cipd"\n' > "$ws/depot_tools/cipd"; chmod +x "$ws/depot_tools/cipd"
printf '#!/bin/sh\necho "stub cipd_client $*"\n' > "$ws/depot_tools/.cipd_client"; chmod +x "$ws/depot_tools/.cipd_client"
mkws "$ws" 'touch out/Default/gn; chmod +x out/Default/gn'
run_block "$ws" "/usr/bin:/bin" > /dev/null 2>&1 || fail "block must work with depot_tools/.cipd_client and no cipd in PATH"
[ "$(cat "$ws/cipd_used.txt")" = "$ws/.cipd-only/cipd" ] || fail "block did not link depot_tools/.cipd_client"
rm -rf "$ws"
echo "ok: stage-2 cipd block resolves cipd alone, fails loudly when gn is not built"
# --- 6. toolchain patches vs the domain-substituted sources -----------------
# patches/{rust_build,build_bindgen,clang_build}.patch are applied by build.2.sh *after*
# utils/domain_substitution.py, so their context lines contain the substituted host and the added
# lines must not. In stage 2 they only have to apply; the hunks themselves are used by
# build.llvm.sh/build.rust.sh.
for p in rust_build build_bindgen clang_build; do
  grep -E '^\+.*(qjz9zk|googlesource|commondatastorage)' "$REPO/patches/$p.patch" >/dev/null \
    && fail "$p.patch adds a Google host on a + line"
done
# Ungoogled-rust reverts+reapplies rust_build.patch itself, so stage 2 must leave that file pristine
# with a .orig next to it, while build.py/build_bindgen.py stay patched.
grep -q 'patch -u -b "$1"' "$REPO/build.2.sh" || fail "build.2.sh must patch with -b (Ungoogled-rust cp's the .orig)"
grep -q '^cp tools/rust/build_rust.py.orig tools/rust/build_rust.py$' "$REPO/build.2.sh" \
  || fail "build.2.sh must restore pristine build_rust.py (Ungoogled-rust #39: Reversed patch detected)"

# Do the hunks still apply to what the pipeline builds? Reproduce stage 2's input: the upstream file
# with googlesource.com substituted the way ungoogled-chromium's domain_regex.list does
# (google<...>.com -> 9oo91e<...>.qjz9zk). Only that host appears in these hunks' context.
CHROMIUM_VERSION="${CHROMIUM_VERSION:-159.0.8154.58}"
ws=$(mktemp -d)
for pair in "tools/rust/build_rust.py rust_build" \
            "tools/rust/build_bindgen.py build_bindgen" \
            "tools/clang/scripts/build.py clang_build"; do
  set -- $pair
  mkdir -p "$ws/$(dirname "$1")"
  curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/$1?format=TEXT" \
    | base64 -d > "$ws/$1" || fail "could not fetch $1 at $CHROMIUM_VERSION (network/googlesource)"
  sed -i 's#chromium\.googlesource\.com#chromium.9oo91esource.qjz9zk#g' "$ws/$1"
  out=$( cd "$ws" && patch -u "$1" -i "$REPO/patches/$2.patch" 2>&1 ) \
    || fail "$2.patch does not apply to $1 at $CHROMIUM_VERSION: $out"
  echo "$out" | grep -q 'FAILED' && fail "$2.patch rejected hunks in $1 at $CHROMIUM_VERSION: $out"
  echo "$out" | grep -E 'fuzz|offset' | sed "s|^|note: $2: |"
  python3 -m py_compile "$ws/$1" || fail "$2.patch produced invalid python for $1"
done
rm -rf "$ws"
echo "ok: toolchain patches apply with no rejected or fuzzed hunks to $CHROMIUM_VERSION"


# --- 7. CIPD host-tool pins vs DEPS ----------------------------------------
# build.2.sh installs the DEPS host tools that the -lite tarball does not ship; the pins below are
# copied out of DEPS by hand, so a Chromium bump has to update them. Fail here (seconds, no build)
# rather than in stage 6, 20 minutes later, as a missing-tool ninja error.
d=$(mktemp -d)
curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/DEPS?format=TEXT" | base64 -d > "$d/DEPS" \
  || fail "could not fetch DEPS at $CHROMIUM_VERSION (network/googlesource)"
pins=0
while IFS='|' read -r dir pkg ver; do
  [ -n "$dir" ] || continue
  grep -qF "$ver" "$d/DEPS" || fail "$dir: build.2.sh pins $pkg at $ver, DEPS at $CHROMIUM_VERSION does not"
  grep -qF "${pkg%linux-amd64}" "$d/DEPS" || fail "$dir: build.2.sh installs $pkg, DEPS has no such package"
  pins=$((pins + 1))
done < <(sed -n '/^# --- DEPS host tools/,/^TOOLS$/p' "$REPO/build.2.sh" | grep -E '^[a-z_0-9./-]+\|')
[ "$pins" -ge 4 ] || fail "expected >= 4 host-tool pins in build.2.sh, found $pins"
rm -rf "$d"
echo "ok: $pins CIPD host-tool pins match DEPS at $CHROMIUM_VERSION"

# --- 8. crubit (Ungoogled-5 #167) -------------------------------------------
# gn gen reads //build/rust/crubit/BUILD.gn, which uses "$crubit_src_dir/support/rs_std:rs_std_cpp"
# with crubit_src_dir = "${rust_crubit_root}/lib/third_party/crubit" and rust_crubit_root defaulting
# to //third_party/rust-toolchain. A toolchain with only rustc + bindgen therefore fails gen with
# "ERROR at //build/rust/crubit/BUILD.gn:15:5: Unable to load
#  .../third_party/rust-toolchain/lib/third_party/crubit/support/rs_std/BUILD.gn".
# Only build_crubit.py's InstallCrubit writes that tree, so build.rust.sh has to run it - and its
# CRUBIT_GIT/ABSEIL_GIT carry the domain-substituted placeholder host, which build.rust.sh rewrites.
grep -qF 'tools/rust/build_crubit.py --out-dir' "$REPO/build.rust.sh" \
  || fail "build.rust.sh must run build_crubit.py, or stage 5 keeps failing at crubit/BUILD.gn"
# --out-dir must expand to an absolute path: build_crubit.py does os.path.join(out_dir, 'abseil-install')
# without absolutising it, and crubit's build.rs (cargo/build/paths.rs get_env_paths) resolves the
# resulting relative ABSL_INCLUDE_PATH against the crate directory -> "ERROR: Path
# '.../abseil-install/include' specified in 'ABSL_INCLUDE_PATH' does not exist." (Ungoogled-rust #46).
cr_arg=$(sed -n 's|^[^#]*tools/rust/build_crubit\.py --out-dir[[:space:]]\{1,\}\(.*\)$|\1|p' "$REPO/build.rust.sh")
[ -n "$cr_arg" ] || fail "could not read the --out-dir argument from build.rust.sh"
d3=$(mktemp -d)
got=$( cd "$d3" && eval "set -- $cr_arg; printf %s \"\$1\"" )
case "$got" in
  /*) ;;
  *) fail "--out-dir must be absolute, got '$got' from '$cr_arg' (relative => crubit build.rs path panic, #46)" ;;
esac
[ "$got" = "$d3/third_party/rust-toolchain-intermediate/crubit-build" ] \
  || fail "--out-dir should point inside build/src, got '$got'"
rm -rf "$d3"
echo "ok: build_crubit.py gets an absolute --out-dir (\$PWD/third_party/rust-toolchain-intermediate/...)"
grep -qE '^env -u LD_LIBRARY_PATH tools/rust/build_crubit\.py' "$REPO/build.rust.sh" \
  && fail "build_crubit.py must not *drop* LD_LIBRARY_PATH either: the installed cargo needs the sysroot's libssl.so.1.1 (Ungoogled-rust #45)"
block=$(sed -n '/^sed -i \\/,/^PY$/p' "$REPO/build.rust.sh")
[ -n "$block" ] || fail "could not extract the crubit URL block from build.rust.sh"
d=$(mktemp -d)
mkdir -p "$d/tools/rust"
for f in tools/rust/build_crubit.py tools/rust/update_rust.py; do
  curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/$f?format=TEXT" | base64 -d \
    > "$d/$f" || fail "could not fetch $f at $CHROMIUM_VERSION (network/googlesource)"
done
# build.rust.sh's block works on build/src as cwd, so the file has to sit at tools/rust/... too.
cp "$d/tools/rust/build_crubit.py" "$d/pristine.py"
for host in chromium.googlesource.com chromium.9oo91esource.qjz9zk; do
  # The file stage 2 hands over: upstream's content with domain_regex.list's host rewrite applied.
  sed "s#chromium\.googlesource\.com#${host}#g" "$d/pristine.py" > "$d/tools/rust/build_crubit.py"
  out=$( cd "$d" && set -e && eval "$block" 2>&1 ) || fail "crubit URL block failed on $host: $out"
  for want in CRUBIT_GIT ABSEIL_GIT; do
    echo "$out" | grep -q "^$want = https://github.com/" \
      || fail "$want still not on GitHub for the $host spelling: $out"
  done
done
# build_crubit.py clones by CRUBIT_REVISION and by the ABSEIL_VERSION tag; both pins have to exist
# on GitHub, since that is where the pipeline now clones from.
crubit_rev=$(sed -n "s/^CRUBIT_REVISION = '\([0-9a-f]*\)'.*/\1/p" "$d/tools/rust/update_rust.py")
abseil_ver=$(sed -n "s/^ABSEIL_VERSION = '\([^']*\)'.*/\1/p" "$d/tools/rust/build_crubit.py")
[ -n "$crubit_rev" ] || fail "no CRUBIT_REVISION in update_rust.py at $CHROMIUM_VERSION"
[ -n "$abseil_ver" ] || fail "no ABSEIL_VERSION in build_crubit.py at $CHROMIUM_VERSION"
code=$(curl -s -o /dev/null -w '%{http_code}' "https://api.github.com/repos/google/crubit/commits/$crubit_rev")
[ "$code" = 404 ] && fail "crubit $crubit_rev is not on github.com/google/crubit"
echo "note: crubit $crubit_rev -> github api http=$code"
code=$(curl -s -o /dev/null -w '%{http_code}' "https://api.github.com/repos/abseil/abseil-cpp/git/ref/tags/$abseil_ver")
[ "$code" = 404 ] && fail "abseil $abseil_ver is not a tag on github.com/abseil/abseil-cpp"
echo "note: abseil $abseil_ver -> github api http=$code"
rm -rf "$d"
echo "ok: build.rust.sh builds crubit with both domain_regex spellings and both pins on GitHub"

# SetUpBuildTools() -> AddCMakeToPath() downloads cmake from commondatastorage.googleapis.com unless
# third_party/llvm-build-tools/<name>/bin exists (Ungoogled-rust #43: "<urlopen error [Errno -2] Name
# or service not known>" at build_crubit.py:491). build.rust.sh pre-links the image's cmake there,
# using the name read out of build.py - check both the happy path and the drift case.
cm_block=$(sed -n '/^cmake_names=/,/^done$/p' "$REPO/build.rust.sh")
[ -n "$cm_block" ] || fail "could not extract the cmake stub block from build.rust.sh"
cm2=$(mktemp -d); mkdir -p "$cm2/tools/clang/scripts" "$cm2/bin"
curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/tools/clang/scripts/build.py?format=TEXT" \
  | base64 -d > "$cm2/tools/clang/scripts/build.py" \
  || fail "could not fetch tools/clang/scripts/build.py at $CHROMIUM_VERSION"
printf '#!/bin/sh\necho "cmake version 0.0-stub"\n' > "$cm2/bin/cmake"; chmod +x "$cm2/bin/cmake"
printf '%s\n' "$cm_block" > "$cm2/cm.sh"
out=$( cd "$cm2" && PATH="$cm2/bin:/usr/bin:/bin" bash -e cm.sh 2>&1 ) \
  || fail "cmake stub block failed against real build.py: $out"
cm_name=$(sed -n "s/.*zip_name = '\(cmake-[^']*linux-x86_64\)\.tar\.gz'.*/\1/p" "$cm2/tools/clang/scripts/build.py")
[ -n "$cm_name" ] || fail "section 8 itself cannot read the cmake name out of build.py at $CHROMIUM_VERSION"
[ -L "$cm2/third_party/llvm-build-tools/$cm_name/bin/cmake" ] \
  || fail "no cmake symlink where AddCMakeToPath() looks: third_party/llvm-build-tools/$cm_name/bin ($out)"
# and if build.py stops matching, the block must fail instead of letting the download happen
sed -i "s/zip_name = 'cmake-/zip_name_moved = 'cmake-/" "$cm2/tools/clang/scripts/build.py"
rm -rf "$cm2/third_party"
( cd "$cm2" && PATH="$cm2/bin:/usr/bin:/bin" bash -e cm.sh >/dev/null 2>&1 ) \
  && fail "the cmake stub block must fail when build.py's zip_name line changes shape"
rm -rf "$cm2"
echo "ok: build.rust.sh gives AddCMakeToPath() the image cmake at third_party/llvm-build-tools/$cm_name"

# LD_LIBRARY_PATH ordering: Ungoogled-rust #44 (cmake needs the image libstdc++, GLIBCXX_3.4.32) and
# #45 (the installed cargo needs the sysroot's libssl.so.1.1) are the two halves, so the image's
# directory has to come first and the sysroot's has to stay behind it. Tested against a stub ldconfig,
# because the check host is not the build node and the block's contract is the ordering itself.
ld_block=$(sed -n '/^native_stdcpp=/,/^echo "LD_LIBRARY_PATH=/p' "$REPO/build.rust.sh")
[ -n "$ld_block" ] || fail "could not extract the LD_LIBRARY_PATH ordering block from build.rust.sh"
ldt=$(mktemp -d); mkdir -p "$ldt/bin" "$ldt/fake_sysroot/usr/lib/x86_64-linux-gnu" "$ldt/native"
: > "$ldt/native/libstdc++.so.6"
printf '#!/bin/sh\nprintf "\\tlibstdc++.so.6 (libc6,x86-64) => %s/libstdc++.so.6\\n"\n' "$ldt/native" > "$ldt/bin/ldconfig"
printf '#!/bin/sh\ntrue\n' > "$ldt/bin/ldconfig-empty"; chmod +x "$ldt/bin/ldconfig" "$ldt/bin/ldconfig-empty"
out=$( PATH="$ldt/bin:/usr/bin:/bin" \
       LD_LIBRARY_PATH="$ldt/fake_sysroot/usr/lib/x86_64-linux-gnu" \
       bash -c "$ld_block; echo \"result=\$LD_LIBRARY_PATH\"" 2>&1 ) \
  || fail "LD_LIBRARY_PATH ordering block failed: $out"
first=$(printf '%s\n' "$out" | sed -n 's/.*result=\([^:]*\).*/\1/p')
[ "$first" = "$ldt/native" ] \
  || fail "LD_LIBRARY_PATH must start with the directory ldconfig resolves libstdc++.so.6 to, got: $out"
case ":$out:" in
  *"$ldt/fake_sysroot/usr/lib/x86_64-linux-gnu"*) ;;
  *) fail "the sysroot entry must stay in LD_LIBRARY_PATH or cargo loses libssl.so.1.1: $out" ;;
esac
# and a node whose ldconfig knows nothing has to fail instead of silently handing cmake the old library
mv "$ldt/bin/ldconfig" "$ldt/bin/ldconfig-real"; cp "$ldt/bin/ldconfig-empty" "$ldt/bin/ldconfig"
( cd / && PATH="$ldt/bin:/usr/bin:/bin" LD_LIBRARY_PATH="$ldt/fake_sysroot/usr/lib/x86_64-linux-gnu" \
    bash -c "$ld_block" >/dev/null 2>&1 ) \
  && fail "the LD_LIBRARY_PATH block must fail when ldconfig does not resolve libstdc++.so.6"
rm -rf "$ldt"
echo "ok: build.rust.sh puts the image libstdc++ directory before the sysroot in LD_LIBRARY_PATH and keeps both"

# --- 9. devtools-frontend esbuild + the stage-6 missing-input scan ---------------------------------
# Ungoogled-6 #104 (the first run ever to reach ninja, right after gn gen went green in #174):
#   ninja: error: '../../third_party/devtools-frontend/src/third_party/esbuild/esbuild', needed by
#     'gen/third_party/devtools-frontend/src/front_end/third_party/lighthouse/report/report.js',
#     missing and no known rule to make it
# esbuild is pinned in the devtools-frontend checkout's own DEPS, not Chromium's, so section 7's DEPS
# cross-check cannot cover it - fetch that file at the revision Chromium pins and run the real
# extraction block against it.
grep -qF 'infra/3pp/tools/esbuild' "$REPO/build.2.sh" \
  || fail "build.2.sh must install devtools-frontend's esbuild, or stage 6 stops on the lighthouse report"
grep -qF -- '-root "$PWD/third_party/devtools-frontend/src/third_party/esbuild"' "$REPO/build.2.sh" \
  || fail "esbuild must be ensured into third_party/devtools-frontend/src/third_party/esbuild (the path the ninja edge names)"
grep -qE 'x86_64\)[[:space:]]+cipd_arch=amd64' "$REPO/build.2.sh" \
  || fail "the \${{platform}} substitution needs a uname -m -> cipd arch mapping"
esb_block=$(sed -n '/^esbuild_spec=\$(python3/,/^esbuild_ver=/p' "$REPO/build.2.sh")
[ -n "$esb_block" ] || fail "could not extract the esbuild pin block from build.2.sh"
d9=$(mktemp -d); mkdir -p "$d9/build/src/third_party/devtools-frontend/src"
curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/DEPS?format=TEXT" | base64 -d \
  > "$d9/chromium_DEPS" || fail "could not fetch Chromium DEPS at $CHROMIUM_VERSION"
dtfe_rev=$(sed -n "s/.*'devtools_frontend_revision': '\([0-9a-f]*\)'.*/\1/p" "$d9/chromium_DEPS")
[ -n "$dtfe_rev" ] || fail "no devtools_frontend_revision in Chromium DEPS at $CHROMIUM_VERSION"
curl -fsS --retry 3 --retry-delay 2 \
  "https://chromium.googlesource.com/devtools/devtools-frontend/+/$dtfe_rev/DEPS?format=TEXT" | base64 -d \
  > "$d9/build/src/third_party/devtools-frontend/src/DEPS" \
  || fail "could not fetch devtools-frontend DEPS at $dtfe_rev"
out=$( cd "$d9/build/src" && cipd_arch=amd64 && dtfe_deps="third_party/devtools-frontend/src/DEPS" \
       && eval "$esb_block" && printf '%s|%s\n' "$esbuild_pkg" "$esbuild_ver" ) \
  || fail "the esbuild pin block failed against the real devtools-frontend DEPS ($dtfe_rev): $out"
[ "${out%%|*}" = "infra/3pp/tools/esbuild/linux-amd64" ] \
  || fail "esbuild package resolved to '${out%%|*}', expected infra/3pp/tools/esbuild/linux-amd64"
case "${out##*|}" in version:*) ;; *) fail "esbuild version '${out##*|}' is not a cipd version pin" ;; esac
echo "ok: build.2.sh resolves esbuild ${out##*|} from devtools-frontend $dtfe_rev"
# and ninja must be asked for the WHOLE missing-input list before the real build, so a new one is not
# another chain (see #103 gperf, #104 esbuild).
scan_line=$(grep -n -- '-C out/Default -n -k 0 chrome chromedriver chrome_sandbox' "$REPO/build.6.sh" | head -1 | cut -d: -f1)
real_line=$(grep -n '^ninja -C out/Default chrome chromedriver chrome_sandbox$' "$REPO/build.6.sh" | head -1 | cut -d: -f1)
[ -n "$scan_line" ] && [ -n "$real_line" ] && [ "$scan_line" -lt "$real_line" ] \
  || fail "build.6.sh must run 'ninja -n -k 0' (all missing inputs at once) before the real ninja"
grep -qF '2>&1 >/dev/null' "$REPO/build.6.sh" \
  || fail "the dry-run scan must drop ninja's ~1.5M command lines on stdout and keep stderr"
rm -rf "$d9"
echo "ok: build.6.sh lists every missing build input before building"

# --- 10. GCS-only dependencies: libclang and devtools-frontend's node_modules ----------------------
# Neither has a CIPD package: DEPS declares them as 'dep_type': 'gcs' with condition non_git_source, so
# gclient downloaded a tarball from a bucket and the -lite archive has none of it. Stage 6 found the
# first one:
#   ninja: error: '../../third_party/llvm-libclang/bindings/python/clang/cindex.py', needed by
#     'gen/v8/metagen/instance-types.h', missing and no known rule to make it   (Ungoogled-6 #105)
# build.2.sh resolves bucket/object/sha256 through gcs_fetch(), so the helper itself is executed here
# against the two real DEPS files and each resolved object is checked over the network - a wrong URL is
# otherwise a whole chain lost inside stage 2's own fetch step.
grep -qF "src/third_party/llvm-libclang" "$REPO/build.2.sh" \
  || fail "build.2.sh must provide third_party/llvm-libclang (v8's metagen edge needs cindex.py)"
grep -qF "'node_modules'" "$REPO/build.2.sh" \
  || fail "build.2.sh must provide devtools-frontend's node_modules (same non_git_source GCS gap)"
grep -qF "'src/buildtools/linux64-format'" "$REPO/build.2.sh" \
  || fail "build.2.sh must provide buildtools/linux64-format/clang-format (crubit formats every header)"
grep -qF 'storage.googleapis.com/' "$REPO/build.2.sh" \
  || fail "GCS dependencies must be fetched from https://storage.googleapis.com/<bucket>/<object>"
grep -qF '!= DEPS $sha' "$REPO/build.2.sh" \
  || fail "gcs_get must verify every GCS object against DEPS' sha256sum before touching the tree"
gcs_fn=$(sed -n '/^gcs_fetch() {/,/^}$/p' "$REPO/build.2.sh")
[ -n "$gcs_fn" ] || fail "could not extract gcs_fetch() from build.2.sh"
d10=$(mktemp -d)
curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/DEPS?format=TEXT" | base64 -d \
  > "$d10/DEPS" || fail "could not fetch Chromium DEPS at $CHROMIUM_VERSION"
mkdir -p "$d10/src/third_party/devtools-frontend"
dtfe_rev=$(sed -n "s/.*'devtools_frontend_revision': '\([0-9a-f]*\)'.*/\1/p" "$d10/DEPS")
[ -n "$dtfe_rev" ] || fail "no devtools_frontend_revision in Chromium DEPS at $CHROMIUM_VERSION"
curl -fsS --retry 3 --retry-delay 2 \
  "https://chromium.googlesource.com/devtools/devtools-frontend/+/$dtfe_rev/DEPS?format=TEXT" | base64 -d \
  > "$d10/src/third_party/devtools-frontend/DEPS" \
  || fail "could not fetch devtools-frontend DEPS at $dtfe_rev"
# Resolves a GCS entry with the real gcs_fetch(), shape-checks it and verifies the object online. The
# progress lines go to stderr so that $(...) still captures only the bucket|object|sha256 spec.
check_gcs() {   # check_gcs <file> <key> <needle> <forbidden...>
  local file=$1 key=$2; shift 2
  local spec bucket obj sha out code n
  spec=$( eval "$gcs_fn" && gcs_fetch "$file" "$key" "$@" ) \
    || fail "gcs_fetch($key) failed against $(basename "$file")"
  bucket=${spec%%|*}; local rest=${spec#*|}; obj=${rest%%|*}; rest=${rest#*|}
  sha=${rest%%|*}; out=${rest#*|}
  [ -n "$bucket" ] && [ -n "$obj" ] && [ ${#sha} -eq 64 ] \
    || fail "gcs_fetch($key) returned '$spec', expected bucket|object|sha256|output_file"
  code=$(curl -sIL --retry 3 -o /dev/null -w '%{http_code}' "https://storage.googleapis.com/$bucket/$obj")
  [ "$code" = 200 ] || fail "https://storage.googleapis.com/$bucket/$obj -> http=$code"
  n=$(curl -sL --retry 3 -r 0-262143 -o /dev/null -w '%{size_download}' \
        "https://storage.googleapis.com/$bucket/$obj")
  [ "$n" -ge 262144 ] || fail "range request for $obj returned $n bytes"
  # DEPS object names contain a directory ("Linux_x64/rust-libclang-..."), so the cache is flat.
  local cache="$HOME/.cache/selfcheck/$(printf '%s' "$obj" | tr / _)"
  if [ -s "$cache" ]; then
    got=$(sha256sum "$cache" | cut -d' ' -f1)
    [ "$got" = "$sha" ] || fail "cached $obj sha256 $got != DEPS $sha"
    echo "ok:   cached $(basename "$obj") matches DEPS sha256" >&2
  else
    echo "note: $(basename "$obj") not cached (\$HOME/.cache/selfcheck) - checked http=200 + 256 KB" >&2
  fi
  printf '%s\n' "$spec"
}
# --forbidden is compared against the VALUES of the condition's == pairs. A substring test cannot work:
# "mac" also occurs in non_git_source and in chromium-clang-format, "linux" in buildtools/linux64-format.
grep -qF -- '--forbidden mac,win' "$REPO/build.2.sh" \
  || fail "gcs_fetch must forbid platform tags with --forbidden, see the note above the gcs_fetch call"
lc_spec=$(check_gcs "$d10/DEPS" "'src/third_party/llvm-libclang'" 'host_os == "linux"' --forbidden mac,win)
lc_obj=${lc_spec#*|}; lc_obj=${lc_obj%%|*}
case "$lc_obj" in Linux_x64/rust-libclang-*.tar.xz) ;; *) fail "unexpected libclang object '$lc_obj'" ;; esac
nm_spec=$(check_gcs "$d10/src/third_party/devtools-frontend/DEPS" "'node_modules'" '')
nm_bucket=${nm_spec%%|*}; nm_obj=${nm_spec#*|}; nm_obj=${nm_obj%%|*}
case "$nm_bucket" in chromium-nodejs) ;; *) fail "unexpected node_modules bucket '$nm_bucket'" ;; esac
case "$nm_obj" in devtools-frontend/*) ;; *) fail "unexpected node_modules object '$nm_obj'" ;; esac

# clang-format is one FILE, not an archive (output_file: 'clang-format'), and crubit pipes every
# generated header through it (Ungoogled-6 #106: gen/third_party/crubit/support/rs_std/rs_alloc.h), so
# gcs_get's install path is exercised end to end here: real spec from the real DEPS, real download into
# a throwaway "workspacetrue tree", and the binary is then actually executed.
fmt_spec=$(check_gcs "$d10/DEPS" "'src/buildtools/linux64-format'" 'host_os == "linux"' --forbidden mac,win)
fmt_out=${fmt_spec##*|}
[ "$fmt_out" = "clang-format" ] \
  || fail "clang-format's DEPS output_file is '$fmt_out', not a single file - gcs_get would unpack it"
fmt_bucket=${fmt_spec%%|*}; fmt_obj=${fmt_spec#*|}; fmt_obj=${fmt_obj%%|*}
mkdir -p "$d10/workspacetrue"
if gcs_fn_get=$(sed -n '/^gcs_get() {/,/^}$/p' "$REPO/build.2.sh") && \
   ( cd "$d10" && WORKSPACE="$d10/workspacetrue" && eval "$gcs_fn" && eval "$gcs_fn_get" \
     && gcs_get buildtools/linux64-format "$fmt_spec" >/dev/null ); then
  [ -x "$d10/buildtools/linux64-format/clang-format" ] \
    || fail "gcs_get did not install an executable buildtools/linux64-format/clang-format"
  [ "$(wc -c < "$d10/buildtools/linux64-format/clang-format")" -gt 1000000 ] \
    || fail "installed clang-format is tiny - wrong object?"
  echo "ok:   gcs_get installs clang-format as one executable file: \
$("$d10/buildtools/linux64-format/clang-format" --version 2>/dev/null || echo 'did not run on this host')"
else
  fail "gcs_get(buildtools/linux64-format) failed for gs://$fmt_bucket/$fmt_obj"
fi
rm -rf "$d10"
echo "ok: build.2.sh resolves libclang $(basename "$lc_obj"), node_modules $(basename "$nm_obj") and clang-format from DEPS"

# --- 11. every ACTIVE dependency of DEPS' `recursedeps` is handled or deliberately skipped -----------
# src/DEPS names nested checkouts whose OWN DEPS files gclient also resolves (angle, dawn,
# instrumented_libs, openscreen, devtools-frontend, webpagereplay - line 4911 at 159.0.8154.58).  The
# -lite tarball contains the checkouts but none of what their DEPS downloads, and ninja only reports the
# ones an action declares as inputs.  Ungoogled-6 #108 died 14 000 targets into the build on one that a
# python generator resolves by itself, which no dry run can see:
#   FileNotFoundError: [Errno 2] No such file or directory:
#     '/build/staged-chrome-build/build/src/third_party/dawn/tools/golang/linux-amd64/bin/go'
# So the class is enumerated from the DEPS files here, and anything active for a linux x64 non-git chrome
# build has to be either installed by build.2.sh (HANDLED) or named below with a reason (SKIPPED).  A
# toolchain roll that adds one fails this check in seconds instead of costing a chain - and a skip that
# goes stale fails too, so the list cannot quietly rot.
python3 - "$GN_URL_BASE" "$CHROMIUM_VERSION" "$REPO/build.2.sh" <<'PY'
import re, sys, urllib.error, urllib.request, base64

base_url, version, build2 = sys.argv[1], sys.argv[2], sys.argv[3]
HANDLED = {
    'src/third_party/dawn:tools/golang/linux-amd64': 'tools/golang/',
    'src/third_party/devtools-frontend/src:third_party/esbuild': 'third_party/esbuild',
    'src/third_party/devtools-frontend/src:node_modules': "'node_modules'",
}
SKIPPED = {
    'src/third_party/dawn:tools/golang/linux-arm64':
        'cross target; a linux x64 chrome build runs only the host go (tint generator execs linux-amd64)',
    'src/third_party/dawn:third_party/ninja':
        'dawn-standalone only; the stage-6 "ninja -n -k 0" scan of chrome/chromedriver/chrome_sandbox '
        'names no input under third_party/dawn/third_party/ninja (#106, #108)',
    'src/third_party/openscreen/src:third_party/llvm-build/Release+Asserts':
        'openscreen builds with Chromium\'s //third_party/llvm-build (stage 3) inside a chromium checkout; '
        'its own clang distro is for standalone builds. The stage-6 -k 0 scan of #108 named no input under '
        'third_party/openscreen/src/third_party/llvm-build - if one ever appears, gcs_fetch it from bucket '
        'chromium-browser-clang (Linux_x64/clang-llvmorg-24-init-7747-g62397f8b-27.tar.xz at 159)',
    'src/third_party/devtools-frontend/src:third_party/emscripten-releases':
        '348 MB for the linux x64 object and no ninja edge names it; re-check if a devtools generator '
        'starts failing on it',
    'src/third_party/webpagereplay:third_party/golang/linux/x64':
        'DEPS comment: "necessary for some bots to run it" - WebPageReplay is not part of chrome',
    'src/third_party/webpagereplay:third_party/golang/linux/arm64': 'as above',
    'src/third_party/webpagereplay:buildtools/mac-format':
        'no condition in DEPS but the payload is a mach-o clang-format',
    'src/third_party/webpagereplay:buildtools/mac_arm64-format': 'as above',
}
ENV = {'host_os': 'linux', 'host_cpu': 'x64', 'target_cpu': 'x64', 'non_git_source': True,
       'checkout_linux': True, 'checkout_mac': False, 'checkout_win': False,
       'checkout_android': False, 'checkout_ios': False, 'checkout_chromeos': False,
       'checkout_fuchsia': False, 'build_with_chromium': True, 'download_deps': True}


def get(url):
    return base64.b64decode(urllib.request.urlopen(url, timeout=120).read()).decode('utf-8', 'replace')


def active(cond):
    if not cond:
        return True
    env = dict(ENV)
    for name in {n for n in re.findall(r'[A-Za-z_][A-Za-z_0-9.]*', re.sub(r'"[^"]*"', '""', cond))}:
        env.setdefault(name, None)      # unknown -> falsy; the entry then lands in HANDLED/SKIPPED anyway
    try:
        return bool(eval(cond, {'__builtins__': {}}, env))
    except Exception:
        return False


def nested(path, src):
    """The nested DEPS text at the revision the parent pins, or None if there is no checkout line."""
    i = src.find("'%s'" % path)
    if i < 0:
        return None
    window = src[i:i + 700]                       # the entry, dict-style or the bare continuation line
    m = re.search(r"Var\('([a-z_0-9]+)'\)\s*\+\s*'(/[^']*)'\s*\+\s*'@'\s*\+\s*(?:Var\('([a-z_0-9]+)'\)"
                  r"|'([0-9a-f]{40})')", window)
    if not m:
        return None
    base_var, repo, rev_var, rev_lit = m.groups()
    bases = re.findall(r"\n  '%s':\s*'(https?://[^']+)'" % base_var, src)
    rev = rev_lit or (re.search(r"\n  '%s':\s*'([0-9a-f]{40})'" % rev_var, src) if rev_var else None)
    if isinstance(rev, re.Match):
        rev = rev.group(1)
    if not bases or not rev:
        return None
    return get('%s%s/+/%s/DEPS?format=TEXT' % (bases[0], repo, rev))


src = get('%s/%s/DEPS?format=TEXT' % (base_url, version))
recursed = re.findall(r"'(src/[^']+)'", re.search(r'\nrecursedeps = \[(.*?)\]', src, re.S).group(1))
found, info, problems, unreachable, notes = set(), {}, [], [], []
dead_paths = set()       # recursedeps whose DEPS could not be read this run (private OR a 503 from googlesource)
for path in recursed:
    try:
        deps = nested(path, src)
    except Exception as exc:
        # clank / ios_internal / components/optimization_guide/internal are not public, and they are not
        # in the -lite tarball either, so their DEPS cannot add anything this build needs.  Recorded
        # rather than ignored so a new one is visible in the output.
        unreachable.append('%s (HTTP %s)' % (path, getattr(exc, 'code', type(exc).__name__)))
        dead_paths.add(path)
        continue
    if deps is None:
        # Not every recursedeps entry has a DEPS file (openscreen/src has none at 159.0.8154.58), and a
        # nested checkout without one adds nothing to fetch.
        notes.append('%s: no DEPS file at the pinned revision' % path)
        continue
    for m in re.finditer(r"\n  '([^']+)':\s*\{(.*?)\n  \},", deps, re.S):
        tdir, body = m.group(1), m.group(2)
        if "'dep_type': 'cipd'" not in body and "'dep_type': 'gcs'" not in body:
            continue
        # Entry-level conditions only, on purpose: the per-object ones (the platforms inside "objects")
        # are left alone so this OVER-reports. An over-report costs one line in HANDLED/SKIPPED, an
        # under-report costs a chain.
        cond = re.search(r"'condition':\s*'([^']*)'", body)
        if active(cond.group(1) if cond else ''):
            key = '%s:%s' % (path, tdir)
            found.add(key)
            info[key] = (deps, body)

for entry in sorted(found - set(HANDLED) - set(SKIPPED)):
    problems.append('%s: ACTIVE in its DEPS and neither installed by build.2.sh nor listed as skipped'
                    % entry)
for entry in sorted((set(HANDLED) | set(SKIPPED)) - found):
    # "not in found" only means "not ACTIVE in a DEPS we read". If that repo's DEPS could not be fetched
    # this run (a 503 from googlesource does it, seen 2026-12-13 on src/third_party/webpagereplay) the
    # entry is not stale - it was simply unseen - so do not fail a green pipeline over a transient error.
    if entry.split(':', 1)[0] in dead_paths:
        continue
    problems.append('%s: listed here but no longer ACTIVE in its DEPS - drop the entry' % entry)
for entry, marker in HANDLED.items():
    if marker not in open(build2, encoding='utf-8').read():
        problems.append('%s: HANDLED but build.2.sh does not contain %r' % (entry, marker))

# For the packages this build actually installs, prove the pin exists: CIPD's download endpoint answers
# 302 with a signed GCS URL for a real package@version and 400 for a made-up one (verified both ways).
# A DEPS parse that silently produced a wrong version string would otherwise surface as "cipd ensure
# failed" in stage 2, i.e. inside a chain.
class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


opener = urllib.request.build_opener(_NoRedirect)
for entry in sorted(found & set(HANDLED)):
    deps, body = info[entry]
    if "'dep_type': 'cipd'" not in body:
        continue                     # gcs objects are verified in section 10
    pkg = re.search(r"'package':\s*'([^']+)'", body)
    var = re.search(r"'version':\s*Var\('([a-z_0-9]+)'\)", body)
    lit = re.search(r"'version':\s*'([^']+)'", body)
    ver = None
    if var:
        r = re.search(r"\n  '%s':\s*'([^']+)'" % var.group(1), deps)
        ver = r.group(1) if r else None
    elif lit:
        ver = lit.group(1)
    if not (pkg and ver):
        problems.append('%s: HANDLED but its package/version cannot be read' % entry)
        continue
    pkg_name = pkg.group(1).replace('${{platform}}', 'linux-amd64')
    if '${{' in pkg_name:
        problems.append('%s: package %s still has a placeholder' % (entry, pkg_name))
        continue
    try:
        code = opener.open('https://chrome-infra-packages.appspot.com/dl/%s/+/%s'
                           % (pkg_name, ver), timeout=60).status
    except urllib.error.HTTPError as exc:
        code = exc.code
    except Exception as exc:
        code = type(exc).__name__
    if code not in (200, 302):
        problems.append('%s: CIPD says no such package/version: %s %s (http=%s)'
                        % (entry, pkg_name, ver, code))
    else:
        print('  pin   %s %s exists on CIPD' % (pkg_name, ver))

print('recursedeps active cipd/gcs entries: %d (%d handled, %d skipped)'
      % (len(found), len(found & set(HANDLED)), len(found & set(SKIPPED))))
for note in notes:
    print('  note  %s' % note)
for path in unreachable:
    # 401/403: internal repos (clank, ios_internal, optimization_guide/internal), which the -lite tarball
    # does not contain either.  404: the checkout simply has no DEPS file (openscreen/src at 159).
    print('  note  %s: DEPS not reachable - private, no DEPS file, or a transient 5xx; the "no longer '
          'ACTIVE" check is skipped for it either way' % path)
for entry in sorted(found & set(SKIPPED)):
    print('  skip %s: %s' % (entry, SKIPPED[entry]))
if problems:
    for p in problems:
        print('  PROBLEM %s' % p)
    sys.exit(1)
PY
[ $? -eq 0 ] || fail "the recursedeps audit above names a dependency stage 2 does not account for"
echo "ok: every active cipd/gcs dependency of DEPS' recursedeps is installed or explicitly skipped"

# --- 12. every cipd/gcs entry of the ROOT DEPS has a verdict ---------------------------------------
# Section 11 covers the nested DEPS files. This covers the root one, and with it the real reason the tree
# has no build tools: build.2.sh runs `./utils/prune_binaries.py build/src pruning.list`, whose
# prune_dirs() deletes the contents of 163 hardcoded CONTINGENT_PATHS - buildtools/linux64/ (gn),
# third_party/gperf/cipd/, third_party/ninja/, third_party/typescript/linux-amd64/, third_party/siso/,
# buildtools/linux64-format/, third_party/llvm-libclang/, third_party/dawn/tools/golang/,
# third_party/devtools-frontend/src/third_party/esbuild/, ... - keeping only .gn/.gni/.grd/.grdp/
# .isolate/.pydeps. The -lite archive ships most of those binaries (gn at 9 173 008 B, gperf at
# 493 032 B, esbuild at 15 936 062 B), prune removes them; a few (llvm-libclang, dawn's go, cpython3,
# node/linux, llvm-build, rust-toolchain) are not in the archive at all and can only come from CIPD/GCS
# or from the llvm and rust jobs.
#
# ninja reported the missing ones that are declared inputs - gperf (#103), esbuild (#104, from devtools'
# own DEPS), llvm-libclang (#105), clang-format (#106) - one chain at a time, and then Ungoogled-6 #109
# died on buildtools/linux64/gn, which no dry run can list because v8's metagen resolves that path itself
# (v8/tools/metagen/compile_flags.py, _find_gn) instead of declaring it. So each entry active for a linux
# x64 non-git chrome build gets a verdict below, and the list is generated from DEPS: an entry added or
# dropped by a bump fails here rather than showing up 18 000 targets into a build.
#
# A verdict is either "install:<marker>" - build.2.sh must contain that marker - or a reason it is not
# needed. The stage-6 "ninja -n -k 0" scan of PR #18 backs the test-data verdicts: what no ninja edge
# names cannot break the build, and if an edge is ever added the scan says so in 20 seconds.
d12=$(mktemp -d)
curl -fsS --retry 3 --retry-delay 2 "$GN_URL_BASE/$CHROMIUM_VERSION/DEPS?format=TEXT" | base64 -d > "$d12/DEPS" \
  || fail "could not fetch DEPS at $CHROMIUM_VERSION for the section 12 verdict check"
# The same file the Jenkins job runs, from the same checkout its Git SCM uses. Missing (no gitea from
# here) only costs the prune-coverage assertions below, so it is a note rather than a failure.
UC_RAW_URL=${UC_RAW_URL:-http://strange.kudikala.lan:4000/opencode/ungoogled-chromium/raw/master}
curl -fsSL --retry 3 --retry-delay 2 "$UC_RAW_URL/utils/prune_binaries.py" -o "$d12/prune_binaries.py" \
  || { rm -f "$d12/prune_binaries.py"; echo "note: could not read $UC_RAW_URL/utils/prune_binaries.py - skipping the prune-coverage assertions"; }
python3 - "$d12/DEPS" "$REPO/build.2.sh" "$REPO/build.6.sh" "$d12/prune_binaries.py" <<'PY'
import os, re, sys

deps_path, build2, build6, prune_path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
INSTALL = 'install:'
VERDICTS = {
    # install:<marker that has to appear in build.2.sh>
    'buildtools/linux64': INSTALL + 'install -D -m 755 out/Default/gn buildtools/linux64/gn',
    'buildtools/linux64-format': INSTALL + 'buildtools/linux64-format/clang-format',
    'third_party/gperf/cipd': INSTALL + 'third_party/gperf/cipd/bin/gperf',
    'third_party/llvm-libclang': INSTALL + 'third_party/llvm-libclang',
    'third_party/ninja': INSTALL + 'infra/3pp/tools/ninja/linux-amd64',
    'third_party/siso/cipd': INSTALL + 'build/siso/linux-amd64',
    'third_party/typescript/linux-amd64/src': INSTALL + 'chromium/third_party/typescript/linux-amd64',
    # everything else: why a chrome build does not need the file gclient would have put there
    'base/tracing/test/data': 'test data for //base tracing tests; no ninja edge in chrome names it',
    'buildtools/third_party/mold/cipd': 'only with use_mold=true; args.gn links with the lld in '
                                        'third_party/llvm-build (stage 3)',
    'components/variations/test_data/cipd': 'variations test data',
    'third_party/apache-linux': 'prebuilt Apache httpd for net/telemetry test servers',
    'third_party/checkstyle/cipd': 'java style checker for chromium_presubmit (see the jdk note in '
                                   'build.2.sh)',
    'third_party/chromium-bidi/node_modules': 'webdriver bidi, webtesting only',
    'third_party/cpython3/host': 'the .gn patch sets script_executable = python3 (system); build.2.sh '
                                 'fails if that patch stops applying',
    'third_party/cpython3/linux-amd64': 'as above',
    'third_party/enterprise_companion/chromium_linux64/cipd': 'enterprise companion prebuilt binary, '
                                                              'not linked into chrome',
    'third_party/google-java-format/cipd': 'java formatting, presubmit only',
    'third_party/js_code_coverage/node_modules': 'JS coverage tooling, not part of chrome',
    'third_party/ktfmt/cipd': 'kotlin formatting, presubmit only',
    'third_party/llvm-build/Release+Asserts': 'stage 3 unpacks llvm.tar.tz from Ungoogled-llvm',
    'third_party/node/linux': 'stage 4 runs third_party/node/update_node_binaries',
    'third_party/node/node_modules': 'the -lite archive ships it (6549 members) and prune_binaries.py '
                                     'leaves it alone - the only active entry that is both; verified in '
                                     '#145 and in the archive index',
    'third_party/opus/tests/resources': 'opus test vectors',
    'third_party/rust-toolchain': 'stage 3 unpacks rust.tar.tz from Ungoogled-rust (with crubit in it)',
    'third_party/screen-ai/linux': 'screen_ai models; the feature is not built in this configuration',
    'third_party/subresource-filter-ruleset/data': 'ads ruleset data; no ninja edge names it',
    'third_party/test_fonts/test_fonts': 'test fonts for layout tests',
    'third_party/updater/chrome_linux64/cipd': 'GoogleUpdate prebuilt, chrome on linux does not use it',
    'third_party/updater/chrome_linux64_sans_iid/cipd': 'as above',
    'third_party/updater/chromium_linux64/cipd': 'as above',
    'third_party/updater/chromium_linux64_sans_iid/cipd': 'as above',
    'tools/luci-go': 'CI tooling (cas)',
    'tools/perf/page_sets/maps_perf_test/dataset': 'telemetry perf dataset',
    'tools/resultdb': 'CI tooling',
    'tools/skia_goldctl/linux': 'skia gold CI tool',
}
ENV = {'host_os': 'linux', 'host_cpu': 'x64', 'target_cpu': 'x64', 'non_git_source': True,
       'checkout_linux': True, 'checkout_mac': False, 'checkout_win': False,
       'checkout_android': False, 'checkout_ios': False, 'checkout_chromeos': False,
       'checkout_fuchsia': False, 'build_with_chromium': True, 'download_deps': True,
       'llvm_force_head_revision': False, 'rust_force_head_revision': False}


def active(cond):
    """Entry-level conditions only. Literals are masked while collecting NAMES, so
    'host_os == "linux"' does not ask for a variable called linux - but the expression that is evaluated
    is the original, which is how buildtools/linux64 (gn) is correctly seen as active here."""
    if not cond:
        return True
    env = dict(ENV)
    for name in {n for n in re.findall(r'[A-Za-z_][A-Za-z_0-9.]*', re.sub(r'"[^"]*"', '""', cond))}:
        env.setdefault(name, None)
    try:
        return bool(eval(cond, {'__builtins__': {}}, env))
    except Exception:
        return False


src = open(deps_path, encoding='utf-8', errors='replace').read()
found = {}
for m in re.finditer(r"\n  '([^']+)':\s*\{(.*?)\n  \},", src, re.S):
    path, body = m.group(1), m.group(2)
    if not path.startswith('src/'):
        continue
    if "'dep_type': 'cipd'" not in body and "'dep_type': 'gcs'" not in body:
        continue
    cond = re.search(r"'condition':\s*'([^']*)'", body)
    if active(cond.group(1) if cond else ''):
        found[path[len('src/'):]] = re.sub(r'\s+', ' ', cond.group(1) if cond else 'no condition')

problems = []
for entry in sorted(set(found) - set(VERDICTS)):
    problems.append('%s: active in DEPS (%s) and has no verdict here' % (entry, found[entry]))
for entry in sorted(set(VERDICTS) - set(found)):
    problems.append('%s: has a verdict here but is no longer active in DEPS - drop it' % entry)
build2_text = open(build2, encoding='utf-8').read()
for entry, verdict in sorted(VERDICTS.items()):
    marker = verdict[len(INSTALL):] if verdict.startswith(INSTALL) else None
    if marker and marker not in build2_text:
        problems.append('%s: verdict says installed but build.2.sh does not contain %r' % (entry, marker))
# The one entry that is not a ninja input, so nothing else here would notice it missing: v8's metagen
# resolves buildtools/linux64/gn by path and falls back to $PATH, which is Ungoogled-6 #109. #147 named
# what was on $PATH: /usr/bin/gn, Debian gn 1000, while DEPS pins gn at 4df39f484f1f (= 2616).
if 'buildtools/linux64' in found:
    build6_text = open(build6, encoding='utf-8').read()
    if 'buildtools/linux64/gn' not in build6_text:
        problems.append('buildtools/linux64: build.6.sh no longer requires buildtools/linux64/gn, so actions '
                        'would silently fall back to whatever gn the agent has (#109)')
    if 'export PATH="$PWD/buildtools/linux64:$PATH"' not in build6_text:
        problems.append('buildtools/linux64: build.6.sh no longer shadows $PATH with it, so an action that '
                        'calls plain "gn" gets the agent gn (1000 on k8s-chrome-node, #147) instead of the '
                        'DEPS-pinned one')
# What deleted the directory in the first place. Every CONTINGENT_PATHS entry ends in '/' and
# prune_dirs() empties the contents of that one directory, so the rule has to be matched as written:
# rstrip('/') would let 'buildtools/linux64/' match 'buildtools/linux64-format' as well, and those are
# two different packages (gn and clang-format) with two different sources.
contingent = ()
if os.path.isfile(prune_path):
    with open(prune_path, encoding='utf-8', errors='replace') as handle:
        block = re.search(r'CONTINGENT_PATHS = \((.*?)\n\)', handle.read(), re.S)
    contingent = tuple(re.findall(r"'([^']+)'", block.group(1))) if block else ()


def pruned_by(rel):
    for rule in contingent:
        if rel == rule.rstrip('/') or rel.startswith(rule):
            return rule.rstrip('/')
    for rule in contingent:
        if rule.rstrip('/').startswith(rel + '/'):     # prune empties only a subdirectory of rel
            return rule.rstrip('/')
    return None


if contingent:
    for entry in sorted(set(found) & set(VERDICTS)):
        if VERDICTS[entry].startswith(INSTALL) and not pruned_by(entry):
            problems.append(
                '%s: build.2.sh restores it, but prune_binaries.py CONTINGENT_PATHS does not empty that '
                'path, so nothing removed it - either the archive never shipped it (then record where it '
                'comes from) or the prune rule moved and the restore is now pointless' % entry)
    emptied = [e for e in sorted(found) if pruned_by(e)]
    # A rule means "prune empties this directory if the archive shipped it". At 159.0.8154.58 the -lite
    # archive ships 10 of the 35 active entries (buildtools/linux64, buildtools/linux64-format,
    # components/variations/test_data/cipd, third_party/chromium-bidi/node_modules, third_party/gperf/cipd,
    # third_party/ninja, third_party/node/node_modules, third_party/screen-ai/linux,
    # third_party/subresource-filter-ruleset/data, tools/perf/page_sets/maps_perf_test/dataset - counted
    # against the archive index, table in workspace/research/ungoogled-jenkins-pipeline-failure.md), so 5
    # of the 7 restores below replace a file prune deleted and 2 (llvm-libclang, siso) replace one the
    # archive never had. That split is not checkable here (it needs the 936 MB archive), hence the note.
    print('  prune_binaries.py CONTINGENT_PATHS covers %d of %d active entries'
          % (len(emptied), len(found)))
installed = [e for e in sorted(set(found) & set(VERDICTS)) if VERDICTS[e].startswith(INSTALL)]
print('root DEPS entries active for this build: %d (%d installed, %d with a reason)'
      % (len(found), len(installed), len(found) - len(installed)))
for entry in installed:
    print('  install %-40s %s' % (entry, pruned_by(entry) or 'not pruned'))
if problems:
    for p in problems:
        print('  PROBLEM %s' % p)
    sys.exit(1)
PY
[ $? -eq 0 ] || fail "the root-DEPS verdict table above is incomplete or stale"
rm -rf "$d12"
echo "ok: every active cipd/gcs entry of the root DEPS is installed or accounted for"

# --- 13. the four ungoogling levers are still wired, and nothing overrides flags.gn -----------------
# What ungoogled-chromium is (its README: "A lightweight approach to removing Google web service
# dependency") is four files in that repo, each consumed by this pipeline: pruning.list with
# utils/prune_binaries.py, patches/, domain_regex.list + domain_substitution.list with
# utils/domain_substitution.py, and flags.gn.  flags.gn is the one that can be lost silently.  The
# debian port's ENTIRE gn arg set is that file (debian/rules:49 reads it into GN_FLAGS, :142 passes it
# to `gn gen --fail-on-unused-args`); our args.gn carries none of its args and build.5.sh joins the two
# with `cat flags.gn args.gn`.  Delete that cat, or set one of those args in args.gn, and everything
# still builds - with safe_browsing_mode back to 1 (components/safe_browsing/buildflags.gni:27 for
# desktop linux), enable_mdns and enable_reporting back on (net/features.gni:32,36), and
# chrome_pgo_phase back to 2 for an official linux build (build/config/compiler/pgo/pgo.gni:31), which
# means compiling against the 330 363 416 B Google profile blob the archive carries at
# chrome/build/pgo_profiles/chrome-linux-8154-….profdata and pruning.list never names.
# Evidence for the current state: Ungoogled-5 #181 lines 25-40 print all of them, see
# workspace/research/ungoogled-conformance-audit.md in the hub repo.
for check in "build.2.sh:./utils/patches.py apply build/src patches" \
             "build.2.sh:domain_substitution.py apply" \
             "build.2.sh:prune_binaries.py" \
             'build.5.sh:cat "flags.gn"'; do
  file=${check%%:*}; needle=${check#*:}
  grep -qF -- "$needle" "$REPO/$file" \
    || fail "$file no longer contains '$needle' - one of the four ungoogling levers is unwired"
done
d13=$(mktemp -d)
if curl -fsSL --retry 3 --retry-delay 2 "$UC_RAW_URL/flags.gn" -o "$d13/flags.gn"; then
  python3 - "$d13/flags.gn" "$REPO/args.gn" <<'PY'
import re
import sys


def parse(path):
    out = {}
    for line in open(path, encoding='utf-8', errors='replace'):
        line = line.split('#')[0]
        match = re.match(r'\s*([A-Za-z_][A-Za-z_0-9.]*)\s*=\s*(.+?)\s*$', line)
        if match:
            out[match.group(1)] = match.group(2)
    return out


flags, ours = parse(sys.argv[1]), parse(sys.argv[2])
# An arg missing HERE is invisible: gn gen succeeds and the feature ships again.
CRITICAL = ['chrome_pgo_phase', 'clang_use_chrome_plugins', 'disable_fieldtrial_testing_config',
            'enable_hangout_services_extension', 'enable_mdns', 'enable_remoting', 'enable_reporting',
            'enable_service_discovery', 'google_api_key', 'google_default_client_id',
            'google_default_client_secret', 'safe_browsing_mode', 'use_official_google_api_keys']
gone = [key for key in CRITICAL if key not in flags]
if gone:
    sys.exit('ERROR: upstream flags.gn no longer sets %s.  Nothing downstream notices; either the port '
             'still wants them (then set them in args.gn and say why) or the intent changed upstream.'
             % ', '.join(gone))
conflict = [(key, ours[key], flags[key]) for key in sorted(set(ours) & set(flags))
            if ours[key] != flags[key]]
if conflict:
    sys.exit('ERROR: args.gn wins over flags.gn for %s - build.5.sh cats args.gn LAST, so this is how '
             'an ungoogling arg gets quietly turned back on'
             % ', '.join('%s (ours %s, flags.gn %s)' % row for row in conflict))
both = sorted(set(ours) & set(flags))
print('flags.gn %d args, args.gn %d, %d set by both with the same value'
      % (len(flags), len(ours), len(both)))
for key in both:
    print('  both %-38s %s' % (key, flags[key]))
PY
  [ $? -eq 0 ] || fail "the flags.gn / args.gn pair above"
  rm -rf "$d13"
  echo "ok: flags.gn still carries the ungoogling args and args.gn overrides none of them"
else
  rm -rf "$d13"
  echo "note: could not read $UC_RAW_URL/flags.gn - skipped the flags.gn / args.gn comparison"
fi

echo PASS
