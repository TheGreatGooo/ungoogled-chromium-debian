#!/bin/bash
set -ex
pushd build/src
tools/rust/build_rust.py --skip-test
export LD_LIBRARY_PATH=$LD_LIBRARY_PATH:$WORKSPACE/build/src/third_party/llvm-build-tools/debian_bullseye_amd64_sysroot/usr/lib/x86_64-linux-gnu
tools/rust/build_bindgen.py

# Crubit.  gn gen reads //build/rust/crubit/BUILD.gn, which uses
# "$crubit_src_dir/support/rs_std:rs_std_cpp" with
#   crubit_src_dir = "${rust_crubit_root}/lib/third_party/crubit"
# (build_overrides/crubit.gni) and rust_crubit_root defaulting to
# //third_party/rust-toolchain (build/config/rust.gni), so a toolchain that only carries rustc and
# bindgen dies before any compile job runs:
#   ERROR at //build/rust/crubit/BUILD.gn:15:5: Unable to load
#   ".../build/src/third_party/rust-toolchain/lib/third_party/crubit/support/rs_std/BUILD.gn"
# (Ungoogled-5 #167, the first run whose rust.tar.tz matched third_party/rust-toolchain/VERSION).
# Chromium's prebuilt CIPD package ships that tree; the last step of build_crubit.py is what puts
# it here (InstallCrubit copies bin/{cc_bindings_from_rs,rs_bindings_from_cc} plus
# lib/third_party/crubit/{BUILD.gn,LICENSE,crubit.gni,support}), and the job's
# "tar czf rust.tar.tz build/src/third_party/rust-toolchain" then carries it to stage 3.
#
# build_crubit.py clones crubit and abseil from their googlesource mirrors, which
# domain_substitution.py has already rewritten to the ungoogled placeholder host; use GitHub
# instead, the same host rust_build.patch ends up with for llvm and rust-src.  Both pins are on
# GitHub: CRUBIT_REVISION 6cdbd6b427cbaf539e32c84d8df42a4830981304 and the abseil tag 20260526.0.
sed -i \
  -e 's|https://chromium\.9oo91esource\.qjz9zk/external/github\.com/|https://github.com/|g' \
  -e 's|https://chromium\.googlesource\.com/external/github\.com/|https://github.com/|g' \
  tools/rust/build_crubit.py
# Check the two constants instead of trusting the sed: a checkout whose domain_regex.list changes
# would otherwise cost a full toolchain build before git fails to resolve a made-up host.
python3 - tools/rust/build_crubit.py <<'PY'
import re, sys
src = open(sys.argv[1]).read()
for name in ('CRUBIT_GIT', 'ABSEIL_GIT'):
    url = re.search(name + r"\s*=\s*\(\s*'([^']+)'", src).group(1)
    print(f'{name} = {url}')
    if not url.startswith('https://github.com/'):
        sys.exit(f'ERROR: {name} does not point at GitHub: {url}')
PY
# AddCMakeToPath() (tools/clang/scripts/build.py, reached from build_crubit.py's SetUpBuildTools)
# fetches cmake from commondatastorage.googleapis.com unless
# third_party/llvm-build-tools/<cmake-...-linux-x86_64>/bin already exists. That host does not
# resolve on k8s-chrome-node: Ungoogled-rust #43 got crubit cloned off GitHub, then died at
# build_crubit.py:491 with
#   urllib.error.URLError: <urlopen error [Errno -2] Name or service not known>
# The condition is only os.path.exists(cmake_dir), and the image's own cmake is what build_rust.py
# used for libxml2 in #42 ("cmake -GNinja -DCMAKE_C_COMPILER=/usr/bin/clang ..."), so point that
# directory at it rather than downloading a second copy. The expected name is read out of build.py,
# so a Chromium bump that moves the cmake version keeps working instead of silently re-enabling the
# download.
cmake_names=$(sed -n "s/.*zip_name = '\(cmake-[^']*linux-x86_64\)\.tar\.gz'.*/\1/p" tools/clang/scripts/build.py)
[ -n "$cmake_names" ] || { echo "ERROR: no linux cmake name in tools/clang/scripts/build.py - AddCMakeToPath() would need commondatastorage.googleapis.com, which does not resolve here"; exit 1; }
system_cmake=$(command -v cmake)
[ -n "$system_cmake" ] || { echo "ERROR: no cmake on PATH to point at - AddCMakeToPath() would have to download it from commondatastorage.googleapis.com, which does not resolve here"; exit 1; }
for name in $cmake_names; do
  dir="third_party/llvm-build-tools/$name/bin"
  if [ ! -d "$dir" ]; then
    mkdir -p "$dir"
    ln -sfn "$system_cmake" "$dir/cmake"
    echo "AddCMakeToPath(): $dir -> $system_cmake (no download)"
  fi
done
# The image's cmake links trixie's libstdc++, and the LD_LIBRARY_PATH exported above for
# build_bindgen.py points at the bullseye sysroot, whose libstdc++.so.6 tops out at GLIBCXX_3.4.28.
# LD_LIBRARY_PATH wins over the default search path, so cmake dies on symbol versions it cannot see:
#   cmake: .../third_party/llvm-build-tools/debian_bullseye_amd64_sysroot/usr/lib/x86_64-linux-gnu/
#          libstdc++.so.6: version `GLIBCXX_3.4.32' not found (required by cmake)
#   ... GLIBCXX_3.4.30, CXXABI_1.3.15, GLIBCXX_3.4.29, CXXABI_1.3.13 ...
#   Running cmake -GNinja -DCMAKE_C_COMPILER=.../llvm-host-install/bin/clang ...
#   Failed.                                          (Ungoogled-rust #44, abseil's configure step)
# Dropping it just for this script is enough: everything hermetic that runs inside it was built
# against the bullseye sysroot and therefore accepts trixie's newer libstdc++, while cmake needs the
# opposite. Crubit's own links are static (CXXSTDLIB='' plus GetCxxRuntimeRustFlags) and the smoke
# test binaries find librustc_driver through the -Clink-args=-Wl,-rpath,$ORIGIN/../lib that
# GetRustcDriverRpathFlags adds.
env -u LD_LIBRARY_PATH cmake --version | head -1
# --out-dir: the default is tempfile.TemporaryDirectory(), i.e. abseil's CMake tree on the
# container's /tmp; on /build it also lets build_crubit_stamp skip an up to date abseil.
env -u LD_LIBRARY_PATH tools/rust/build_crubit.py --out-dir third_party/rust-toolchain-intermediate/crubit-build

cp third_party/rust-toolchain/VERSION third_party/rust-toolchain/INSTALLED_VERSION
# build/src/third_party/rust-toolchain