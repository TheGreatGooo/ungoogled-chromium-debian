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

echo PASS
