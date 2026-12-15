#!/bin/bash
set -ex
echo "2----------------------------------------------------------------"
# This one line is the reason most of the "missing dependency" work in this script exists.  It does two
# jobs (utils/prune_binaries.py):
#   1. prune_dirs(): deletes the *contents* of 163 hardcoded CONTINGENT_PATHS directories, among them
#      every host build tool the archive ships - buildtools/linux64/ (gn), third_party/gperf/cipd/,
#      third_party/ninja/, third_party/typescript/linux-amd64/, third_party/siso/, third_party/siso/cipd/,
#      buildtools/linux64-format/, third_party/llvm-libclang/, third_party/llvm-build/,
#      third_party/rust-toolchain/, third_party/node/linux/, third_party/cpython3/,
#      third_party/dawn/tools/golang/, third_party/devtools-frontend/src/third_party/esbuild/.
#      It keeps only .gn/.gni/.grd/.grdp/.isolate/.pydeps (KEEP_SUFFIXES) plus two KEEP_FILES.
#   2. prune_files(): deletes the 11 755 individual files of pruning.list.
# So the -lite archive is NOT the thing that lacks these binaries - chromium-159.0.8154.58-lite.tar.xz
# does ship buildtools/linux64/gn (9 173 008 B, mode 755), third_party/gperf/cipd/bin/gperf (493 032 B),
# third_party/ninja/ninja (416 480 B), the devtools esbuild (15 936 062 B), typescript (127 files).  It
# does not ship third_party/llvm-libclang, dawn's tools/golang, cpython3, node/linux, llvm-build or
# rust-toolchain - those have to come from CIPD/GCS or from the llvm/rust jobs.  The full per-entry table
# (archive members x CONTINGENT_PATHS x DEPS, all three read out of the real files) is in
# workspace/research/ungoogled-jenkins-pipeline-failure.md.
# Two things to know about this call:
#   * Its log lines "INFO: Exists|Absent: <path>" are useless: prune_dirs() tests Path(cpath).exists()
#     relative to the *cwd* while pruning unpack_root / cpath (prune_binaries.py:277 vs :278), so from the
#     job workspace every path reports "Absent" whatever the tree contains.  Do not conclude anything
#     about the archive from them; the inventory at the end of this script is the one that is true.
#   * --keep-contingent-paths turns step 1 off, which would restore the archive's gn/gperf/ninja/
#     typescript/esbuild/clang-format in one flag (and ~100 MB more tree).  Not used: stage 6's disk
#     margin is the binding constraint (45 G free, a symbol_level=0 build wants 25-35 G), and the
#     restores below are already green.  If CIPD/GCS egress ever dies, that flag - or extracting the
#     needed members out of build/download_cache/chromium-<ver>-lite.tar.xz, which downloads.py has
#     already hash-verified - is the offline way to get every tool except the six listed as unshipped.
./utils/prune_binaries.py build/src pruning.list
echo "3----------------------------------------------------------------"
./utils/patches.py apply build/src patches
echo "4----------------------------------------------------------------"
./utils/domain_substitution.py apply -r domain_regex.list -f domain_substitution.list -c build/domsubcache.tar.gz build/src

# Chromium >= 157 runs every gn exec_script and every ninja python action through the
# hermetic CPython3 in //third_party/cpython3/host. That directory is a CIPD package
# (DEPS), so it does not exist in the -lite tarball we unpack and gn gen dies with
# "concurrent_links.gni: Script returned non-zero exit code ... Returned 127".
# Use the system interpreter; -N keeps this idempotent across rebuilds.
# patch's -d applies to the patch file as well as the target, so cd instead: the
# ../../ path matches the other patch invocations at the bottom of this script.
( cd build/src && patch -p1 -N -i ../../buildScript/ungoogled-chromium-debian-main/patches/hermetic_python.patch ) \
  || grep -q 'script_executable = "python3"' build/src/.gn \
  || { echo "ERROR: .gn not patched - upstream changed script_executable, update patches/hermetic_python.patch"; exit 1; }
mkdir -p build/src/third_party/cpython3/host/bin
ln -sfn "$(command -v python3)" build/src/third_party/cpython3/host/bin/python3

echo "5----------------------------------------------------------------"
mkdir -p build/src/out/Default
pushd build/src
# tools/gn/build/gen.py (Chromium 159+) installs pinned toolchain packages through cipd, which this
# image does not ship: "tools/gn/build/pinned.py:88: cipd executable not found in PATH" -> no
# out/Default/gn. depot_tools provides cipd, but depot_tools on PATH also puts its gn/ninja/python
# *shims* first, and the ninja shim needs depot_tools' bundled python, which nothing here installs:
#   python3_bin_reldir.txt not found. need to initialize depot_tools by running gclient,
#   update_depot_tools or ensure_bootstrap.
#   CalledProcessError: Command '['ninja', '-C', '.../out/Release/gn_build', 'gn', '-j', '4']'
#   returned non-zero exit status 1                      <- Ungoogled-2 #125, cipd worked, gn did not
# So use depot_tools exactly once, to fetch its self-bootstrapping cipd client
# (depot_tools/.cipd_client), then put ONLY that binary on PATH as "cipd". Verified standalone:
#   PATH=/usr/bin:/bin depot_tools/.cipd_client version -> cipd 2.10.0 (infra/tools/cipd/linux-amd64)
# depot_tools' bootstrap/bootstrap.py is not involved either way: it installs depot_tools' bundled
# python, now requires --bootstrap-name, and is what killed Ungoogled-2 #123.
DEPOT="$WORKSPACE/depot_tools"
if ! command -v cipd >/dev/null 2>&1; then
  [ -d "$DEPOT" ] || \
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git "$DEPOT"
  DEPOT_TOOLS_UPDATE=0 PATH="$DEPOT:$PATH" cipd version >/dev/null || \
    { echo "ERROR: could not fetch the cipd client (no network to chrome-infra-packages.appspot.com?)"; exit 1; }
fi
CIPD_ONLY="$WORKSPACE/.cipd-only"
mkdir -p "$CIPD_ONLY"
if [ -x "$DEPOT/.cipd_client" ]; then
  ln -sfn "$DEPOT/.cipd_client" "$CIPD_ONLY/cipd"
else
  ln -sfn "$(command -v cipd)" "$CIPD_ONLY/cipd"
fi
# Explicit "|| exit 1": the stage 2 Jenkins shell step ignores this script's exit status
# (Ungoogled-2 #122, #123, #125 all died mid-script and still reported Finished: SUCCESS), so a
# silent fall-through here would send stage 5 off to look for a gn that was never built.
( export PATH="$CIPD_ONLY:$PATH"
  cipd version >/dev/null
  ./tools/gn/bootstrap/bootstrap.py --skip-generate-buildfiles -j4 -o out/Default/ ) \
  || { echo "ERROR: stage 2 gn bootstrap failed - stage 5 will have no gn"; exit 1; }
[ -x "$WORKSPACE/build/src/out/Default/gn" ] || \
  { echo "ERROR: gn bootstrap succeeded but produced no out/Default/gn"; exit 1; }

pushd $WORKSPACE/build/src/build/linux/sysroot_scripts
python3 -m venv .venv
source .venv/bin/activate
pip3 install requests
./generate_keyring.sh

ARCH="amd64"
LLVM_BUILD_TOOLS_DIR="$WORKSPACE/build/src/third_party/llvm-build-tools"
DEBIAN_SYSROOT_EXPECTED="$LLVM_BUILD_TOOLS_DIR/debian_bullseye_${ARCH}_sysroot"
mkdir -p $DEBIAN_SYSROOT_EXPECTED
pushd $DEBIAN_SYSROOT_EXPECTED
tar xvf "$WORKSPACE/sysroots/archive/build/src/out/sysroot-build/bullseye/debian_bullseye_${ARCH}_sysroot.tar.xz"
echo "dec7a3a0fc5b83b909cba1b6d119077e0429a138eadef6bf5a0f2e03b1904631" > "$DEBIAN_SYSROOT_EXPECTED/stamp"
popd

ARCH="i386"
LLVM_BUILD_TOOLS_DIR="$WORKSPACE/build/src/third_party/llvm-build-tools"
DEBIAN_SYSROOT_EXPECTED="$LLVM_BUILD_TOOLS_DIR/debian_bullseye_${ARCH}_sysroot"
mkdir -p $DEBIAN_SYSROOT_EXPECTED
pushd $DEBIAN_SYSROOT_EXPECTED
tar xvf "$WORKSPACE/sysroots/archive/build/src/out/sysroot-build/bullseye/debian_bullseye_${ARCH}_sysroot.tar.xz"
echo "b53933120bb08ffc38140a817e3f0f99782254a6bf9622271574fa004e8783a4" > "$DEBIAN_SYSROOT_EXPECTED/stamp"
popd

ARCH="armhf"
LLVM_BUILD_TOOLS_DIR="$WORKSPACE/build/src/third_party/llvm-build-tools"
DEBIAN_SYSROOT_EXPECTED="$LLVM_BUILD_TOOLS_DIR/debian_bullseye_arm_sysroot"
mkdir -p $DEBIAN_SYSROOT_EXPECTED
pushd $DEBIAN_SYSROOT_EXPECTED
tar xvf "$WORKSPACE/sysroots/archive/build/src/out/sysroot-build/bullseye/debian_bullseye_${ARCH}_sysroot.tar.xz"
echo "fe81e7114b97440262bce004caf02c1514732e2fa7f99693b2836932ad1c4626" > "$DEBIAN_SYSROOT_EXPECTED/stamp"
popd

ARCH="arm64"
LLVM_BUILD_TOOLS_DIR="$WORKSPACE/build/src/third_party/llvm-build-tools"
DEBIAN_SYSROOT_EXPECTED="$LLVM_BUILD_TOOLS_DIR/debian_bullseye_${ARCH}_sysroot"
mkdir -p $DEBIAN_SYSROOT_EXPECTED
pushd $DEBIAN_SYSROOT_EXPECTED
tar xvf "$WORKSPACE/sysroots/archive/build/src/out/sysroot-build/bullseye/debian_bullseye_${ARCH}_sysroot.tar.xz"
echo "308e23faba3174bd01accfe358467b8a40fad4db4c49ef629da30219f65a275f" > "$DEBIAN_SYSROOT_EXPECTED/stamp"
popd

ARCH="riscv64"
LLVM_BUILD_TOOLS_DIR="$WORKSPACE/build/src/third_party/llvm-build-tools"
DEBIAN_SYSROOT_EXPECTED="$LLVM_BUILD_TOOLS_DIR/debian_trixie_${ARCH}_sysroot"
mkdir -p $DEBIAN_SYSROOT_EXPECTED
pushd $DEBIAN_SYSROOT_EXPECTED
tar xvf "$WORKSPACE/sysroots/archive/build/src.riscv64/out/sysroot-build/trixie/debian_trixie_${ARCH}_sysroot.tar.xz"
echo "6c924a8f88bb4731f3c2334c6ae5b5da47d5ca196ff571a91071f104dbacecad" > "$DEBIAN_SYSROOT_EXPECTED/stamp"
popd


popd

cd $WORKSPACE
pushd build/src
# The three toolchain scripts are patched AFTER utils/domain_substitution.py, so the patch context
# carries the substituted host (chromium.9oo91esource.qjz9zk) that these hunks undo, together with
# the CIPD/CDS downloads and cmake and ncursesw fetches they must not do. They only run in the
# Ungoogled-llvm/-rust jobs (build.llvm.sh, build.rust.sh); stage 6 uses the prebuilt toolchains.
# A hunk that silently stops applying is how Ungoogled-llvm ended up running
#   fatal: unable to access 'https://chromium.9oo91esource.qjz9zk/external/github.com/llvm/llvm-project/'
# so fail here, loudly, instead. Hunks regenerated for 159.0.8154.58; "bash selfcheck.sh" re-checks
# them against the real sources.
TOOLCHAIN_PATCHES="../../buildScript/ungoogled-chromium-debian-main/patches"
for pair in "tools/rust/build_rust.py rust_build" \
            "tools/rust/build_bindgen.py build_bindgen" \
            "tools/clang/scripts/build.py clang_build"; do
  set -- $pair
  # -b keeps tools/...py.orig (the pristine file) next to the patched one. Ungoogled-rust needs it:
  # that job reverts and re-applies rust_build.patch itself, and "cp: cannot stat
  # 'tools/rust/build_rust.py.orig': No such file or directory" is how #39 died.
  patch -u -b "$1" -i "$TOOLCHAIN_PATCHES/$2.patch" \
    || { echo "ERROR: $2.patch does not apply to $1 - upstream changed it, regenerate the patch"; exit 1; }
done
# patch tolerates fuzz, and a fuzzed hunk can land in the wrong place, so check the result parses.
python3 -m py_compile tools/rust/build_rust.py tools/rust/build_bindgen.py tools/clang/scripts/build.py \
  || { echo "ERROR: toolchain patches produced invalid python"; exit 1; }
# Leave build_rust.py pristine: Ungoogled-rust applies rust_build.patch with its own patch call, which
# aborts on "Reversed (or previously applied) patch detected!" and then skips all 5 hunks
# (Ungoogled-rust #39). Whether that job restores the .orig before or after patching, a pristine file
# plus an existing .orig works, and that is the state Ungoogled-rust #38 succeeded with. build.py and
# build_bindgen.py stay patched - nothing else patches them, and the ungoogled-llvm job runs build.py
# straight out of this tarball.
cp tools/rust/build_rust.py.orig tools/rust/build_rust.py
# --- DEPS host tools (CIPD) -----------------------------------------------------------------------
# The prune call above empties CONTINGENT_PATHS, which takes out every host tool the archive shipped, and
# the ones it did not ship were already gone (their DEPS entries are conditioned on non_git_source, so
# gclient would have fetched them and the -lite tarball excludes them).  Either way the tree has no tools,
# and ninja dies one dependency per 20-minute chain, e.g. Ungoogled-6 #103 (the last stage-5-green run)
#   ninja: error: '../../third_party/gperf/cipd/bin/gperf', needed by
#     'gen/third_party/blink/renderer/core/css/parser/at_rule_descriptors.cc', missing and no known
#     rule to make it
# Below are the linux-x64 entries of DEPS at 159.0.8154.58 as "target dir|package|version" with
# ${{platform}} resolved. "bash selfcheck.sh" (section 7) re-checks every pin against DEPS, so a
# Chromium bump fails there in seconds instead of here after 20 minutes.  (CIPD is a little wasteful for
# gperf/ninja/typescript, whose copies the archive had before prune took them - see the note on the prune
# call.  Wasteful, but proven on this node, so it stays.)
#   Left out on purpose:
#   third_party/jdk/current  - DEPS: "Needed on Linux for use on chromium_presubmit (for checkstyle)"
#   third_party/cpython3/*   - stage 2 symlinks the system python instead (see the .gn patch above)
#   third_party/node/*       - stage 4 runs third_party/node/update_node_binaries
while IFS='|' read -r tool_dir tool_pkg tool_ver; do
  [ -n "$tool_dir" ] || continue
  # -root has to be absolute; the .cipd/ state it writes stays inside the tool directory.
  printf '%s %s\n' "$tool_pkg" "$tool_ver" > "$WORKSPACE/cipd-tool.ensure"
  "$CIPD_ONLY/cipd" ensure -root "$PWD/$tool_dir" -ensure-file "$WORKSPACE/cipd-tool.ensure" \
    || echo "WARNING: cipd ensure $tool_pkg -> $tool_dir failed; stage 6 will show whether it was needed"
done <<TOOLS
third_party/gperf/cipd|infra/3pp/tools/gperf/linux-amd64|version:3@3.2.chromium.1
third_party/ninja|infra/3pp/tools/ninja/linux-amd64|version:3@1.12.1.chromium.4
third_party/siso/cipd|build/siso/linux-amd64|git_revision:59d84e3b054313652b74928f5a9c550f4a951723
third_party/typescript/linux-amd64/src|chromium/third_party/typescript/linux-amd64|version:2@7.0.2
TOOLS
# gperf is not insurance, the blink idl/parser generators run it for `chrome`, so stop here rather
# than let stage 6 rediscover it. The others above only warn.
[ -x third_party/gperf/cipd/bin/gperf ] \
  || { echo "ERROR: no third_party/gperf/cipd/bin/gperf - prune_binaries.py emptied the directory and cipd could not refill it (no egress to chrome-infra-packages.appspot.com?)"
       echo "       the archive has it (cwd is build/src): ../build/download_cache/chromium-*-lite.tar.xz"
       exit 1; }
# --- buildtools/linux64/gn: the one host tool that is not a ninja input ------------------------------
# DEPS gets gn from CIPD, so a binary (non-git) checkout always has it:
#   'src/buildtools/linux64': {'packages': [{'package': 'gn/gn/linux-${{arch}}',
#                                            'version': Var('gn_version')}],
#                              'dep_type': 'cipd', 'condition': 'host_os == "linux" and non_git_source'}
# and this tree has no file there because the prune call at the top of this script empties
# CONTINGENT_PATHS 'buildtools/linux64/' - even though chromium-159.0.8154.58-lite.tar.xz ships
# buildtools/linux64/gn at 9 173 008 bytes mode 755 (checked in the archive stage 1 downloaded).
# Nothing breaks in stage 5 because that uses this script's own bootstrap build (out/Default/gn, above).
# It breaks in stage 6, inside an action, because build tools that need gn look for it at the DEPS path
# and then fall back to $PATH - v8's metagen (tools/metagen/compile_flags.py, _find_gn) does exactly
# that.  Ungoogled-6 #109 got 18 839 / 57 881 targets in and died with a gn diagnostic stage 5 never
# produced for the same //.gn and the same args.gn:
#   [metagen] `gn desc .../out/tmp79wv3v1k //v8:v8_base_without_compiler(...) ` failed (exit 1)
#   ERROR at //.gn:480:5: Assignment had no effect.
#     You set the variable "allow_circular_includes_from_allowlist" here and it was unused ...
# //.gn:479-481 at this tag really is an assignment the file never reads again, and gn only reports that
# when the value is unused AT RUN TIME, so it is version- AND arg-dependent: whatever gn was on the
# agent's PATH (buildtools/linux64/ is absent, so _find_gn took its shutil.which("gn") fallback) rejected
# what out/Default/gn accepted.  The invariant every other chromium build has is "one gn for gen and for
# desc", so restore it with the binary this script just built: gn's source at 159 is in the tree itself
# (tools/gn, bootstrapped above - the gn checkout that git checkouts pull via DEPS is gone), so
# out/Default/gn is this version's gn, byte-identical to what stage 5 runs, and copying needs no download.
echo "gn on the agent PATH (before): $(command -v gn || echo 'none')"
echo "  PATH gn version: $(gn --version 2>&1 | head -1)"
install -D -m 755 out/Default/gn buildtools/linux64/gn
[ -x buildtools/linux64/gn ] || { echo "ERROR: could not install buildtools/linux64/gn"; exit 1; }
echo "buildtools/linux64/gn: $(buildtools/linux64/gn --version) (copied from out/Default/gn: $(out/Default/gn --version))"
# --- devtools-frontend's own DEPS: esbuild ---------------------------------------------------------
# esbuild is in neither DEPS list above nor Chromium's DEPS (grep for it there finds nothing), and the
# first run that ever reached ninja needed it:
#   ninja: error: '../../third_party/devtools-frontend/src/third_party/esbuild/esbuild', needed by
#     'gen/third_party/devtools-frontend/src/front_end/third_party/lighthouse/report/report.js',
#     missing and no known rule to make it                          (Ungoogled-6 #104)
# It comes from the devtools-frontend checkout's own DEPS, same "condition: non_git_source" reason the
# main one's host tools are missing:
#   'third_party/esbuild': {'packages': [{'package': 'infra/3pp/tools/esbuild/${{platform}}',
#                                        'version': 'version:3@0.28.2.chromium.2'}],
#                           'dep_type': 'cipd', 'condition': 'non_git_source'}
# Read the pin out of that file rather than copying it here: it is the file that defines the
# requirement, so a devtools roll changes the version without touching this script, and a format change
# fails at once instead of ninja missing the binary two hours later.
dtfe_deps="third_party/devtools-frontend/src/DEPS"
[ -f "$dtfe_deps" ] || { echo "ERROR: $dtfe_deps missing - the devtools-frontend checkout was not unpacked"; exit 1; }
case "$(uname -m)" in
  x86_64)  cipd_arch=amd64 ;;
  aarch64) cipd_arch=arm64 ;;
  *)       cipd_arch="$(uname -m)" ;;
esac
esbuild_spec=$(python3 - "$dtfe_deps" "linux-$cipd_arch" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
entry = re.search(r"'third_party/esbuild'\s*:\s*\{(.*?)\n  \},", src, re.S)
if not entry or "'dep_type': 'cipd'" not in entry.group(1):
    sys.exit("ERROR: no cipd 'third_party/esbuild' entry in devtools-frontend DEPS - format changed, "
             "and stage 6 needs that binary for the lighthouse report generator")
pkg = re.search(r"'package':\s*'([^']+)'", entry.group(1))
ver = re.search(r"'version':\s*'([^']+)'", entry.group(1))
if not pkg or not ver:
    sys.exit("ERROR: the 'third_party/esbuild' cipd entry has no package/version - format changed")
print('%s|%s' % (pkg.group(1).replace('${{platform}}', sys.argv[2]), ver.group(1)))
PY
) || { echo "ERROR: could not read the esbuild pin from $dtfe_deps"; exit 1; }
esbuild_pkg=${esbuild_spec%%|*}
esbuild_ver=${esbuild_spec##*|}
echo "esbuild: $esbuild_pkg $esbuild_ver"
case "$esbuild_pkg" in
  *'${{'*) { echo "ERROR: the esbuild package name still carries a \${{platform}} placeholder"; exit 1; } ;;
esac
mkdir -p third_party/devtools-frontend/src/third_party/esbuild
printf '%s %s\n' "$esbuild_pkg" "$esbuild_ver" > "$WORKSPACE/cipd-esbuild.ensure"
"$CIPD_ONLY/cipd" ensure -root "$PWD/third_party/devtools-frontend/src/third_party/esbuild" \
  -ensure-file "$WORKSPACE/cipd-esbuild.ensure" \
  || echo "WARNING: cipd ensure $esbuild_pkg -> third_party/devtools-frontend/src/third_party/esbuild failed"
[ -x third_party/devtools-frontend/src/third_party/esbuild/esbuild ] \
  || { echo "ERROR: no third_party/devtools-frontend/src/third_party/esbuild/esbuild - the ninja edge for"; echo "       gen/third_party/devtools-frontend/src/front_end/third_party/lighthouse/report/report.js has no";
       echo "       rule to make it without it, which is exactly Ungoogled-6 #104."; exit 1; }
third_party/devtools-frontend/src/third_party/esbuild/esbuild --version


# --- third_party/dawn's Go toolchain (dawn is one of DEPS' `recursedeps`) ----------------------------
# A dependency ninja cannot declare, so the stage-6 dry run cannot see it either.  Ungoogled-6 #108 got
# 14 000 / 57 881 targets in and then died inside an action whose whole command line is python:
#   python3 ../../third_party/dawn/tools/generate-sources-gn.py gen
#   FileNotFoundError: [Errno 2] No such file or directory:
#     '/build/staged-chrome-build/build/src/third_party/dawn/tools/golang/linux-amd64/bin/go'
# That script resolves the go binary for itself (tools/golang/<cipd-platform>/bin/go, line 43), and the
# package comes from dawn's OWN DEPS - which gclient resolves because src/DEPS lists
# 'src/third_party/dawn' under `recursedeps` (deps at 159.0.8154.58, line 4911, together with angle,
# instrumented_libs, openscreen, devtools-frontend and webpagereplay).  The -lite tarball has none of
# that recursion:
#   'tools/golang/linux-amd64': {'packages': [{'package': 'infra/3pp/tools/go/linux-amd64',
#                                              'version': Var('dawn_go_version')}],
#                                'dep_type': 'cipd',
#                                'condition': '(checkout_android or checkout_linux) and non_git_source'}
# The linux-arm64 twin is for building dawn itself on/of an arm machine; a linux x64 chrome needs only
# the host one.  Note this is the entry my first nested-DEPS audit threw away by filtering out conditions
# mentioning checkout_android - "selfcheck.sh section 11" now fails on any active recursedeps entry that
# is neither installed here nor explicitly skipped, so the next one is a failing check, not a chain.
# Verified off this hub before merging (dawn at 8630c3c627c4b76719efac8be0824cb43b26d1c3, go 1.26.6, i.e.
# the same pin): the identical command, with GOPROXY=off and an empty HOME, exits 0 in 21 s and writes
# exactly the 27 files the ninja edge names (gen/src/tint/lang/core/enums.cc, ...).  cmd/gen/sources
# imports only stdlib and in-module packages, so no module downloads are needed and stage 6 needs no
# proxy.golang.org - see the Go environment block in build.6.sh.
dawn_deps="third_party/dawn/DEPS"
[ -f "$dawn_deps" ] || { echo "ERROR: $dawn_deps missing - the dawn checkout was not unpacked"; exit 1; }
go_spec=$(python3 - "$dawn_deps" "linux-$cipd_arch" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
entry = re.search(r"'tools/golang/%s':\s*\{(.*?)\n  \}," % sys.argv[2], src, re.S)
if not entry or "'dep_type': 'cipd'" not in entry.group(1):
    sys.exit("ERROR: no cipd 'tools/golang/%s' entry in dawn DEPS - format changed, and tint's"
             " generate-sources-gn.py needs that go binary" % sys.argv[2])
pkg = re.search(r"'package':\s*'([^']+)'", entry.group(1))
var = re.search(r"'version':\s*Var\('([a-z_0-9]+)'\)", entry.group(1))
lit = re.search(r"'version':\s*'([^']+)'", entry.group(1))
ver = None
if var:                       # 'version': Var('dawn_go_version') -> resolve the variable below
    found = re.search(r"\n  '%s':\s*'([^']+)'" % var.group(1), src)
    ver = found.group(1) if found else None
elif lit:
    ver = lit.group(1)
if not (pkg and ver):
    sys.exit("ERROR: could not resolve the go package/version in dawn DEPS (var=%s)"
             % (var.group(1) if var else '-'))
print('%s|%s' % (pkg.group(1), ver))
PY
) || { echo "ERROR: could not read the go pin from $dawn_deps"; exit 1; }
go_pkg=${go_spec%%|*}; go_ver=${go_spec##*|}
echo "dawn go: $go_pkg $go_ver"
mkdir -p "third_party/dawn/tools/golang/linux-$cipd_arch"
printf '%s %s\n' "$go_pkg" "$go_ver" > "$WORKSPACE/cipd-dawn-go.ensure"
"$CIPD_ONLY/cipd" ensure -root "$PWD/third_party/dawn/tools/golang/linux-$cipd_arch" \
  -ensure-file "$WORKSPACE/cipd-dawn-go.ensure" \
  || echo "WARNING: cipd ensure $go_pkg -> third_party/dawn/tools/golang/linux-$cipd_arch failed"
go_bin="third_party/dawn/tools/golang/linux-$cipd_arch/bin/go"
[ -x "$go_bin" ] \
  || { echo "ERROR: no $go_bin - tint's generate-sources-gn.py cannot produce"; echo "       gen/src/tint/lang/core/enums.cc, which is exactly Ungoogled-6 #108."; exit 1; }
"$go_bin" version


# --- GCS-only dependencies (the -lite tarball has none of them) -------------------------------------
# DEPS entries with "dep_type": 'gcs' are files gclient pulled out of a Google Cloud bucket, so unlike
# the host tools above there is no CIPD package to fall back on. Three are needed to build `chrome`,
# all gated on non_git_source / host_os == "linux", and stage 6 found them one chain at a time until
# the -k 0 scan started listing them up front:
#   src/third_party/llvm-libclang                 #105 - v8's metagen action imports cindex.py
#   third_party/devtools-frontend/src/node_modules   - npm packages behind devtools' own generators
#   src/buildtools/linux64-format                #106 - crubit formats every generated header with it:
#     ninja: error: '../../buildtools/linux64-format/clang-format', needed by
#       'gen/third_party/crubit/support/rs_std/rs_alloc.h', missing and no known rule to make it
# Every value is read out of the DEPS files rather than copied here, so a roll changes them without an
# edit and a restructured entry fails in stage 2 in seconds instead of in stage 6 two hours later.
gcs_fetch() {   # gcs_fetch <deps-file> <entry-key> <condition-needle> [--forbidden <a,b,c>]
  local deps=$1 key=$2; shift 2
  python3 - "$deps" "$key" "$@" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
key, args = sys.argv[2], sys.argv[3:]
# --forbidden takes comma-separated platform tags, compared against the VALUES of the condition's
# `var == "value"` pairs rather than as substrings: "mac" occurs inside non_git_source and inside the
# chromium-clang-format bucket, and "linux" inside buildtools/linux64-format, so a substring test
# rejects exactly the object that is wanted here. The flag's own value must not become a needle either
# (seen here: "no object matches host_os == \"linux\", mac,win").
forbidden, needles, skip = [], [], False
for arg in args:
    if skip:
        forbidden = [v for v in arg.split(',') if v]
        skip = False
    elif arg == '--forbidden':
        skip = True
    elif arg and not arg.startswith('--'):
        needles.append(arg)
if key not in src:
    sys.exit("ERROR: no %s entry in %s - something in the build still needs it, re-read how DEPS "
             "fetches it now" % (key, sys.argv[1]))
# Slice key -> "\n  }," rather than bracket-match: these entries hold "objects": [ { ... }, ... ] and a
# regex body ending at "\n      }" silently truncates the LAST object's fields (seen here: the linux
# libclang entry parsed as having no sha256sum). Nested braces are indented 4 and 6, so "\n  }," is
# the only top-level end.
entry = src[src.index(key):src.index('\n  },', src.index(key))]
bucket = re.search(r"'bucket':\s*'([^']+)'", entry)
if not bucket:
    sys.exit("ERROR: the %s entry in %s has no bucket" % (key, sys.argv[1]))
# A condition may be written once for the whole entry (buildtools/linux64-format) or per object
# (third_party/llvm-libclang, where the four platforms are four objects). gclient treats the entry-level
# one as inherited by every object, so both are matched together - searching the whole entry instead
# would read the FIRST object's condition as the entry's.
head = entry[:entry.index("'objects'")] if "'objects'" in entry else entry
head_cond = re.search(r"'condition':\s*'([^']*)'", head)
head_cond = head_cond.group(1) if head_cond else ''
for obj in re.finditer(r"\n      \{(.*?)\n      \}", entry, re.S):
    body = obj.group(1)
    name = re.search(r"'object_name':\s*'([^']+)'", body)
    sha = re.search(r"'sha256sum':\s*'([0-9a-f]{64})'", body)
    cond = re.search(r"'condition':\s*'([^']*)'", body)
    if not (name and sha):
        continue
    cond = (head_cond + ' ' + (cond.group(1) if cond else '')).strip()
    values = {v for _, v in re.findall(r"([A-Za-z_][A-Za-z_0-9.]*)\s*==\s*\"([^\"]*)\"", cond)}
    if values & set(forbidden):
        continue
    if not needles or any(n in cond for n in needles):
        # output_file decides what gclient does with the download: absent means "the archive is the
        # dependency directory", "*.tar.gz" means unpack it there, anything else ("clang-format") is a
        # single file written verbatim. Emit it instead of guessing per call site.
        out = re.search(r"'output_file':\s*'([^']*)'", body)
        print('%s|%s|%s|%s' % (bucket.group(1), name.group(1), sha.group(1), out.group(1) if out else ''))
        break
else:
    sys.exit("ERROR: no object of %s in %s matches %s (forbidden: %s)"
             % (key, sys.argv[1], ', '.join(needles), ', '.join(forbidden) or '-'))
PY
}

# gcs_get <destination-dir> <spec>      spec from gcs_fetch: bucket|object|sha256|output_file
# Caches under $WORKSPACE so a re-run of stage 2 does not refetch, verifies sha256 before touching the
# tree, then either unpacks (libclang, node_modules) or installs one file (clang-format).
gcs_get() {
  local dir=$1 spec=$2
  local bucket=${spec%%|*} rest=${spec#*|}
  local obj=${rest%%|*}; rest=${rest#*|}
  local sha=${rest%%|*} out=${rest#*|}
  local cache="$WORKSPACE/$(printf '%s' "$obj" | tr / _)"
  if [ ! -s "$cache" ]; then
    # --retry: each of these is a stage-6 blocker and one dropped 25 MB transfer costs a whole chain.
    curl -fsSL --retry 5 --retry-delay 10 --connect-timeout 30 \
      -o "$cache" "https://storage.googleapis.com/$bucket/$obj" \
      || { echo "ERROR: could not download gs://$bucket/$obj (storage.googleapis.com - see the egress"
           echo "       table at the end of this script)"; return 1; }
  fi
  local got
  got=$(sha256sum "$cache" | cut -d' ' -f1)
  [ "$got" = "$sha" ] || { echo "ERROR: $cache sha256 $got != DEPS $sha"; return 1; }
  mkdir -p "$dir"
  case "$out" in
    *.tar|*.tar.gz|*.tgz|*.tar.xz|*.tar.bz2|*.tbz2) tar -xf "$cache" -C "$dir" ;;
    '') tar -xf "$cache" -C "$dir" ;;                       # the archive IS the dependency directory
    *)  install -m 755 "$cache" "$dir/$out" ;;              # one binary, written where DEPS says
  esac
  echo "  gs://$bucket/$obj -> $dir${out:+/$out} ($out)"
}


# --- third_party/llvm-libclang ----------------------------------------------------------------------
# Ungoogled-6 #105 (the stage-6 dry run, one item on its list):
#   ninja: error: '../../third_party/llvm-libclang/bindings/python/clang/cindex.py', needed by
#     'gen/v8/metagen/instance-types.h', missing and no known rule to make it
# Reachability, the thing every fix here has hinged on: storage.googleapis.com is NOT the host that
# killed Ungoogled-rust #43 (that was commondatastorage.googleapis.com) and it answers from this hub
# minutes after #105 - 200, 23 178 056 bytes, sha256 == DEPS, unpacking to 16 members / 110 MB:
#   bindings/python/clang/{cindex.py,__init__.py}   include/clang-c   lib/libclang.so
# The CIPD attempt below covers a node whose resolver disagrees; the egress table at the end of this
# script settles it per run from the log that will already exist.
if [ -f third_party/llvm-libclang/bindings/python/clang/cindex.py ]; then
  echo "third_party/llvm-libclang already in the tree - nothing to fetch"
else
  clang_spec=$(gcs_fetch DEPS "'src/third_party/llvm-libclang'" 'host_os == "linux"' --forbidden mac,win) \
    || { echo "ERROR: could not read the llvm-libclang GCS entry out of DEPS"; exit 1; }
  lc_bucket=${clang_spec%%|*}; lc_rest=${clang_spec#*|}; lc_obj=${lc_rest%%|*}
  if ! gcs_get third_party/llvm-libclang "$clang_spec"; then
    # No egress to storage.googleapis.com: try the CIPD mirror of libclang, same mechanism as the host
    # tools above.  Its version is NOT what DEPS pins, so this is a warning rather than a silent win:
    # a libclang that does not match third_party/llvm-build shows up as metagen errors.  No DEPS entry
    # for this package exists at 159.0.8154.58, so the name itself is a guess - hence the describe
    # first, which prints what is available if the guess is wrong.
    printf 'infra/3pp/tools/libclang/linux-%s latest\n' "$cipd_arch" > "$WORKSPACE/cipd-libclang.ensure"
    "$CIPD_ONLY/cipd" describe "infra/3pp/tools/libclang/linux-$cipd_arch" 2>&1 | head -12 || true
    "$CIPD_ONLY/cipd" ensure -root "$PWD/third_party/llvm-libclang" \
      -ensure-file "$WORKSPACE/cipd-libclang.ensure" \
      || echo "WARNING: the CIPD libclang fallback failed too - the GCS bucket is the only source DEPS knows"
  fi
  [ -f third_party/llvm-libclang/bindings/python/clang/cindex.py ] \
    || { echo "ERROR: no third_party/llvm-libclang/bindings/python/clang/cindex.py - the ninja edge for";
         echo "       gen/v8/metagen/instance-types.h has no rule to make it without it, which is exactly";
         echo "       Ungoogled-6 #105.  gs://$lc_bucket/$lc_obj is what DEPS fetches.";
         exit 1; }
  echo "llvm-libclang ok: $(du -sh third_party/llvm-libclang | cut -f1) $(ls third_party/llvm-libclang | tr '\n' ' ')"
fi


# --- third_party/devtools-frontend/src/node_modules --------------------------------------------------
# PR #18's dry run was what made #105 print its whole list instead of one entry per chain, and the
# nested devtools-frontend DEPS has one more non_git_source gap of the same kind:
#   'node_modules': { 'dep_type': 'gcs', 'bucket': 'chromium-nodejs', 'condition': 'non_git_source',
#     'objects': [{ 'object_name': 'devtools-frontend/c67f7262...',   # the name IS the sha256
#                   'sha256sum': 'c67f7262...', 'size_bytes': 25471299,
#                   'output_file': 'node_modules.tar.gz' }] }
# Checked here rather than waited for, because the esbuild edge came from the very same subtree and a
# stage-6 round trip costs 45 minutes. Verified from this hub: 200 / 25 471 299 bytes,
# sha256 c67f72622077f8d20a0d641e63f95772120577b846ace3e3d434db9f13188350 == DEPS, 19 307 members with
# .bin/ acorn esbuild ... at the top level, i.e. it unpacks straight into
# third_party/devtools-frontend/src/.
# NOT fetched from that file: third_party/emscripten-releases (348 MB) is gated on
# checkout_cxx_debugging_extension_deps, which is False for a chrome build - the scan in build.6.sh
# would name it if that ever changes.
dtfe_src="third_party/devtools-frontend/src"
if [ -d "$dtfe_src/node_modules" ]; then
  echo "devtools-frontend node_modules present ($(ls "$dtfe_src/node_modules" | wc -l) entries) - nothing to fetch"
else
  nm_spec=$(gcs_fetch "$dtfe_src/DEPS" "'node_modules'" '') \
    || { echo "ERROR: could not read the node_modules GCS entry out of $dtfe_src/DEPS"; exit 1; }
  nm_bucket=${nm_spec%%|*}; nm_rest=${nm_spec#*|}; nm_obj=${nm_rest%%|*}
  # $dtfe_src, not node_modules: the archive's own top level is the package list (.bin/, acorn/, ...).
  gcs_get "$dtfe_src" "$nm_spec" \
    || { echo "ERROR: devtools generators read packages from $dtfe_src/node_modules and it cannot be";
         echo "       built without them, so this cannot be skipped either."; exit 1; }
  [ -d "$dtfe_src/node_modules" ] \
    || { echo "ERROR: unpacking gs://$nm_bucket/$nm_obj did not create $dtfe_src/node_modules - the";
         echo "       archive layout changed, look at 'tar tzf' before guessing another -C target."; exit 1; }
  echo "node_modules ok: $(ls "$dtfe_src/node_modules" | wc -l) entries, $(du -sh "$dtfe_src/node_modules" | cut -f1)"
fi


# --- buildtools/linux64-format (clang-format) --------------------------------------------------------
# Ungoogled-6 #106, one item again, and this one is crubit's own fault line: every header crubit
# generates is piped through clang-format, so the bindgen step for support/rs_std needs the binary:
#   ninja: error: '../../buildtools/linux64-format/clang-format', needed by
#     'gen/third_party/crubit/support/rs_std/rs_alloc.h', missing and no known rule to make it
# DEPS pins it as ONE file, not an archive - which is why gcs_get needs output_file:
#   'src/buildtools/linux64-format': { 'dep_type': 'gcs', 'bucket': 'chromium-clang-format',
#     'condition': 'host_os == "linux" and non_git_source',
#     'objects': [{ 'object_name': 'f5485c39451137ee943021a0fb63738b306c5026',
#                   'sha256sum': '5d384f2a3e72f01c5c61dd07e3a2577723cfa20c8c019131467f00fb6da8a75c',
#                   'size_bytes': 3764032, 'output_file': 'clang-format' }] }
# Verified from this hub: 200 / 3 764 032 bytes, sha256 == DEPS, and it runs:
#   clang-format version 23.0.0git (.../llvm-project 20b6ec66967ac2a8f932863c1abf251e5b17a843)
if [ -x buildtools/linux64-format/clang-format ]; then
  echo "buildtools/linux64-format/clang-format present - nothing to fetch"
else
  fmt_spec=$(gcs_fetch DEPS "'src/buildtools/linux64-format'" 'host_os == "linux"' --forbidden mac,win) \
    || { echo "ERROR: could not read the clang-format GCS entry out of DEPS"; exit 1; }
  fmt_bucket=${fmt_spec%%|*}; fmt_rest=${fmt_spec#*|}; fmt_obj=${fmt_rest%%|*}
  gcs_get buildtools/linux64-format "$fmt_spec" \
    || { echo "ERROR: crubit formats every generated header with clang-format, e.g.";
         echo "       gen/third_party/crubit/support/rs_std/rs_alloc.h - stage 6 cannot run without it.";
         exit 1; }
  [ -x buildtools/linux64-format/clang-format ] \
    || { echo "ERROR: no buildtools/linux64-format/clang-format after installing gs://$fmt_bucket/$fmt_obj";
         exit 1; }
  # Not the pinned version that matters, only proof the file is an executable ELF for this arch: the
  # error otherwise is a ninja action failing after 20 minutes with "Exec format error".
  buildtools/linux64-format/clang-format --version
fi


# --- network reachability (informational, but decisive for the fixes above) ------------------------
# Every fix in this pipeline has been a host that does not resolve, and each one cost a full chain to
# discover - #43 died on commondatastorage.googleapis.com, and the two options for libclang were
# "download from a GCS bucket" or "use CIPD".  Ten seconds here says which class applies, in the run
# where it matters, instead of inferring it from the next failure.
echo "=== egress check ==="
for h in github.com raw.githubusercontent.com crates.io chrome-infra-packages.appspot.com \
         storage.googleapis.com commondatastorage.googleapis.com chromium.googlesource.com; do
  ip=$(getent hosts "$h" | awk '{print $1; exit}')
  printf '  %-40s dns=%-16s http=%s\n' "$h" "${ip:-NONE}" \
    "$(curl -s -o /dev/null -m 8 -w '%{http_code}' "https://$h/" 2>/dev/null || echo FAIL)"
done


# --- diagnostics only, nothing here fails the build ---------------------------------------------
# Prints what the image has, so the answer to "symlink a system tool or fetch the CIPD package?" and
# stage 6's first error arrive in the same cycle.
echo "=== stage 2 diagnostics ==="
sed -n '1,4p' /etc/os-release 2>/dev/null || echo "no /etc/os-release"
echo "nproc=$(nproc 2>/dev/null) $(grep MemTotal /proc/meminfo 2>/dev/null)"
df -h /build 2>/dev/null | tail -1
for tool in gperf ninja java node npx tsc cmake python3 unzip xz patch pigz git clang clang++ lld mold; do
  printf '%-8s %s\n' "$tool" "$(command -v "$tool" 2>/dev/null || echo MISSING)"
done
# The version too, not just the path. Six of the tools this build installs come from CIPD/GCS, and the
# alternative the reference port uses (ungoogled-chromium-archlinux PKGBUILD:295-306) is to symlink the
# distro binary into the same third_party/... directory. Whether that is safe here is a version question
# against the DEPS pins (gperf version:3@3.2.chromium.1, typescript, esbuild 0.28.2.chromium.2,
# dawn go 1.26.6), so print what the image has instead of guessing it from a chain.
# See workspace/research/ungoogled-conformance-audit.md F1 in the hub repo.
for tool in gperf ninja tsc cmake; do
  printf '%-14s %s\n' "$tool-version" "$("$tool" --version 2>&1 | head -1)"
done
# --- every cipd/gcs entry DEPS would have gclient fetched, present or not ---------------------------
# ninja reports only the missing dependencies an action declares as inputs, one per chain (#103 gperf,
# #104 esbuild, #105 llvm-libclang, #106 clang-format), and gn (#109) went further still: a tool an
# action resolves by path at RUN time is not a ninja input at all, so no dry run can list it.  This
# prints the reality for every entry active for a linux x64 non-git build, and says WHY each missing one
# is missing - emptied by prune_binaries.py CONTINGENT_PATHS (the archive had it) or never shipped by the
# archive (so only CIPD/GCS/the llvm and rust jobs can supply it).  "Was it there?" and "where do I get
# it from?" become one grep instead of one 45-minute chain.  The verdict for each (installed here /
# another stage / not part of chrome) is in selfcheck.sh section 12.
python3 - <<'PY' || echo "WARNING: the DEPS inventory failed - not a build failure"
import os, re

src = open('DEPS', encoding='utf-8', errors='replace').read()
# The build's own settings, from args.gn and this build's host: conditions in DEPS are python and are
# evaluated by gclient against these.
ENV = {'host_os': 'linux', 'host_cpu': 'x64', 'target_cpu': 'x64', 'non_git_source': True,
       'checkout_linux': True, 'checkout_mac': False, 'checkout_win': False,
       'checkout_android': False, 'checkout_ios': False, 'checkout_chromeos': False,
       'checkout_fuchsia': False, 'build_with_chromium': True, 'download_deps': True,
       'llvm_force_head_revision': False, 'rust_force_head_revision': False}


def active(cond):
    """Entry-level condition only: per-object ones pick platforms inside one entry."""
    if not cond:
        return True
    env = dict(ENV)
    # Literals are masked when collecting names, so host_os == "linux" does not ask for a variable
    # called linux; the expression that is evaluated is the original.
    for name in {n for n in re.findall(r'[A-Za-z_][A-Za-z_0-9.]*', re.sub(r'"[^"]*"', '""', cond))}:
        env.setdefault(name, None)          # unknown variable -> falsy, like an unset gclient var
    try:
        return bool(eval(cond, {'__builtins__': {}}, env))
    except Exception:
        return False


rows, absent = [], []
# utils/prune_binaries.py, from the ungoogled-chromium checkout the job's Git SCM put around build/src
# (cwd here is build/src, and line 4 of this script ran ../utils/prune_binaries.py).  Anything under one
# of its CONTINGENT_PATHS had its contents deleted; anything else that is missing was never in the
# archive at all.  That distinction decides whether the fix is "restore it (from CIPD, GCS or the
# download cache)" or "the build does not need it", so print it instead of making the next reader open
# prune_binaries.py at 2 a.m.
prune_rules = ()
for prune_src in ('../utils/prune_binaries.py', '../../utils/prune_binaries.py'):
    try:
        with open(prune_src, encoding='utf-8', errors='replace') as handle:
            rules = re.search(r'CONTINGENT_PATHS = \((.*?)\n\)', handle.read(), re.S)
        prune_rules = tuple(re.findall(r"'([^']+)'", rules.group(1))) if rules else ()
        break
    except OSError:
        continue


def pruned_by(rel):
    """Every CONTINGENT_PATHS entry ends in '/' and prune_binaries.py deletes the *contents* of that one
    directory, so test the rule as given: rstrip('/') would make 'buildtools/linux64/' match
    'buildtools/linux64-format' too, and those two are different DEPS packages (gn and clang-format).
    A rule may also sit *inside* rel - third_party/screen-ai/linux has only the rule
    'third_party/screen-ai/linux/resources/', and the archive's 11 files are under resources/, so prune is
    still why that directory looks empty. Hence the second pass."""
    for rule in prune_rules:
        if rel == rule.rstrip('/') or rel.startswith(rule):
            return rule.rstrip('/')
    for rule in prune_rules:
        if rule.rstrip('/').startswith(rel + '/'):
            return rule.rstrip('/') + ' - only this subdirectory'
    return None


for m in re.finditer(r"\n  '([^']+)':\s*\{(.*?)\n  \},", src, re.S):
    path, body = m.group(1), m.group(2)
    kind = 'cipd' if "'dep_type': 'cipd'" in body else ('gcs' if "'dep_type': 'gcs'" in body else None)
    if not kind or not path.startswith('src/'):
        continue
    cond = re.search(r"'condition':\s*'([^']*)'", body)
    if not active(cond.group(1) if cond else ''):
        continue
    rel = path[len('src/'):]
    megabytes = sum(int(s) for s in re.findall(r"'size_bytes':\s*(\d+)", body)) // (1024 * 1024)
    have = os.path.isdir(rel) or os.path.exists(rel)
    if have:
        status = 'present'
    else:
        rule = pruned_by(rel)
        # No prune rule means the archive had nothing there either: every DEPS-populated directory the
        # archive ships is in CONTINGENT_PATHS (checked entry by entry against the archive index for
        # 159.0.8154.58, table in workspace/research/ungoogled-jenkins-pipeline-failure.md).
        status = ('ABSENT, emptied by prune_binaries.py (%s)' % rule if rule
                  else 'ABSENT, no prune rule - the archive ships it neither')
    rows.append('%-52s %-4s %6s MB  %s' % (rel, kind, megabytes or '-', status))
    if not have:
        absent.append(rel)
print('=== DEPS entries active for this build: %d, missing from the tree: %d (prune rules: %d) ==='
      % (len(rows), len(absent), len(prune_rules)))
for line in sorted(rows):
    print('  ' + line)
PY
