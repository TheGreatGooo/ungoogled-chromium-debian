#!/bin/bash
set -ex
echo "2----------------------------------------------------------------"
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
# chromium-<ver>-lite.tar.xz ships no binaries, and every host tool DEPS installs through CIPD is
# conditioned on non_git_source: gclient would have fetched them, this tarball does not have them, so
# ninja dies one dependency per 20-minute chain, e.g. Ungoogled-6 #103 (the last stage-5-green run)
#   ninja: error: '../../third_party/gperf/cipd/bin/gperf', needed by
#     'gen/third_party/blink/renderer/core/css/parser/at_rule_descriptors.cc', missing and no known
#     rule to make it
# Below are the linux-x64 entries of DEPS at 159.0.8154.58 as "target dir|package|version" with
# ${{platform}} resolved. "bash selfcheck.sh" (section 7) re-checks every pin against DEPS, so a
# Chromium bump fails there in seconds instead of here after 20 minutes. Left out on purpose:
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
  || { echo "ERROR: no third_party/gperf/cipd/bin/gperf - the -lite tarball has no host tools and cipd could not supply one (no egress to chrome-infra-packages.appspot.com?)"; exit 1; }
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


# --- GCS-only dependencies (the -lite tarball has none of them) -------------------------------------
# DEPS entries with "dep_type": 'gcs' are tarballs gclient pulled out of a Google Cloud bucket, so
# unlike the host tools above there is no CIPD package to fall back on. Two are needed to build
# `chrome` and both gate on non_git_source:
#   src/third_party/llvm-libclang            - v8's metagen action imports the clang python bindings
#   third_party/devtools-frontend/src/node_modules - npm packages behind devtools' own generators
# Every value is read out of the DEPS files rather than copied here, so a roll changes them without an
# edit and a restructured entry fails in stage 2 in seconds instead of in stage 6 two hours later.
gcs_fetch() {   # gcs_fetch <deps-file> <entry-key> <condition-needle> [<forbidden-needle>...]
  local deps=$1 key=$2; shift 2
  python3 - "$deps" "$key" "$@" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
key, needles, forbidden = sys.argv[2], [a for a in sys.argv[3:] if a], ()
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
for obj in re.finditer(r"\n      \{(.*?)\n      \}", entry, re.S):
    body = obj.group(1)
    name = re.search(r"'object_name':\s*'([^']+)'", body)
    sha = re.search(r"'sha256sum':\s*'([0-9a-f]{64})'", body)
    cond = re.search(r"'condition':\s*'([^']*)'", body)
    if not (name and sha):
        continue
    cond = cond.group(1) if cond else ''
    if any(n in cond for n in forbidden):
        continue
    if not needles or any(n in cond for n in needles):
        print('%s|%s|%s' % (bucket.group(1), name.group(1), sha.group(1)))
        break
else:
    sys.exit("ERROR: no object of %s in %s matches %s" % (key, sys.argv[1], ', '.join(needles)))
PY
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
  clang_spec=$(gcs_fetch DEPS "'src/third_party/llvm-libclang'" 'host_os == "linux"' 'mac' 'win') \
    || { echo "ERROR: could not read the llvm-libclang GCS entry out of DEPS"; exit 1; }
  lc_bucket=${clang_spec%%|*}; lc_rest=${clang_spec#*|}; lc_obj=${lc_rest%%|*}; lc_sha=${lc_rest##*|}
  echo "llvm-libclang: gs://$lc_bucket/$lc_obj"
  lc_tgz="$WORKSPACE/llvm-libclang.tar.xz"
  if [ ! -s "$lc_tgz" ]; then
    # --retry because this is the only stage-6 blocker and a 23 MB transfer failing once costs an
    # entire chain; -z so a 404 page is not unpacked as a tree.
    curl -fsSL --retry 5 --retry-delay 10 --connect-timeout 30 \
      -o "$lc_tgz" "https://storage.googleapis.com/$lc_bucket/$lc_obj" \
      || lc_tgz=""
  fi
  if [ -n "$lc_tgz" ] && [ -s "$lc_tgz" ]; then
    got=$(sha256sum "$lc_tgz" | cut -d' ' -f1)
    [ "$got" = "$lc_sha" ] || { echo "ERROR: $lc_tgz sha256 $got != DEPS $lc_sha"; exit 1; }
    mkdir -p third_party/llvm-libclang
    tar -xJf "$lc_tgz" -C third_party/llvm-libclang
  else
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
         echo "       Ungoogled-6 #105.  gs://$lc_bucket/$lc_obj (sha256 $lc_sha) is what DEPS fetches.";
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
  nm_bucket=${nm_spec%%|*}; nm_rest=${nm_spec#*|}; nm_obj=${nm_rest%%|*}; nm_sha=${nm_rest##*|}
  echo "node_modules: gs://$nm_bucket/$nm_obj"
  nm_tgz="$WORKSPACE/devtools-node_modules.tar.gz"
  if [ ! -s "$nm_tgz" ]; then
    curl -fsSL --retry 5 --retry-delay 10 --connect-timeout 30 \
      -o "$nm_tgz" "https://storage.googleapis.com/$nm_bucket/$nm_obj" || nm_tgz=""
  fi
  [ -n "$nm_tgz" ] && [ -s "$nm_tgz" ] \
    || { echo "ERROR: could not download gs://$nm_bucket/$nm_obj for devtools-frontend's node_modules.";
         echo "       Neither could it be skipped: devtools generators read packages from there."; exit 1; }
  got=$(sha256sum "$nm_tgz" | cut -d' ' -f1)
  [ "$got" = "$nm_sha" ] || { echo "ERROR: $nm_tgz sha256 $got != DEPS $nm_sha"; exit 1; }
  # $dtfe_src, not node_modules: the archive's own top level is the package list (.bin/, acorn/, ...).
  tar -xzf "$nm_tgz" -C "$dtfe_src"
  [ -d "$dtfe_src/node_modules" ] \
    || { echo "ERROR: unpacking gs://$nm_bucket/$nm_obj did not create $dtfe_src/node_modules - the";
         echo "       archive layout changed, look at 'tar tzf' before guessing another -C target."; exit 1; }
  echo "node_modules ok: $(ls "$dtfe_src/node_modules" | wc -l) entries, $(du -sh "$dtfe_src/node_modules" | cut -f1)"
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
for dir in third_party/gperf/cipd third_party/ninja third_party/siso/cipd third_party/typescript \
           third_party/node third_party/node/linux third_party/node/node_modules \
           third_party/llvm-build Release third_party/rust-toolchain; do
  printf '%-38s %s\n' "$dir" "$(ls "$dir" 2>/dev/null | head -5 | tr '\n' ' ')"
  [ -d "$dir" ] || echo "$dir -> absent"
done
