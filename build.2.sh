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
# out/Default/gn. depot_tools' "cipd" is a wrapper that fetches the real client on first use, so
# having depot_tools on PATH is the whole fix. depot_tools' bootstrap/bootstrap.py only installs
# depot_tools' bundled python, now requires --bootstrap-name, and is what killed Ungoogled-2 #123
# ("bootstrap.py: error: the following arguments are required: --bootstrap-name").
# PATH stays scoped to the subshell so depot_tools' gn/ninja/python shims never leak into the build;
# DEPOT_TOOLS_UPDATE=0 stops depot_tools rewriting its own checkout mid-build.
if ! command -v cipd >/dev/null 2>&1; then
  [ -d "$WORKSPACE/depot_tools" ] || \
    git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git "$WORKSPACE/depot_tools"
fi
# Explicit "|| exit 1": the stage 2 Jenkins shell step ignores this script's exit status
# (Ungoogled-2 #122 and #123 both died mid-script and still reported Finished: SUCCESS), so a
# silent fall-through here would send stage 5 off to look for a gn that was never built.
( export PATH="$WORKSPACE/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0
  cipd version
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
patch -u tools/rust/build_rust.py -i ../../buildScript/ungoogled-chromium-debian-main/patches/rust_build.patch
patch -u tools/rust/build_bindgen.py -i ../../buildScript/ungoogled-chromium-debian-main/patches/build_bindgen.patch
patch -u tools/clang/scripts/build.py -i ../../buildScript/ungoogled-chromium-debian-main/patches/clang_build.patch 
