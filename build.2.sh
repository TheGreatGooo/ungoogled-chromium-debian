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
