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
# Unsetting it is not enough, though: the hermetic cargo needs the *same* directory, because Chromium
# builds Rust against the bullseye sysroot's OpenSSL 1.1 and the installed cargo has it as a
# DT_NEEDED.  With PR #15's "env -u" abseil configured and installed fine and then cargo died:
#   third_party/rust-toolchain/bin/cargo: error while loading shared libraries: libssl.so.1.1:
#     cannot open shared object file: No such file or directory
#   Running .../third_party/rust-toolchain/bin/cargo build --release --verbose --locked
#     -p cc_bindings_from_rs --bin cc_bindings_from_rs -p rs_bindings_from_cc ...
#   Failed.                                          (Ungoogled-rust #45)
# The loader resolves each DT_NEEDED separately and walks LD_LIBRARY_PATH in order, so the fix is
# ordering rather than removal: put the directory the *native* loader would pick for libstdc++.so.6 in
# front of the sysroot.  cmake then takes libstdc++ from trixie (it needs GLIBCXX_3.4.32) while
# cargo's libssl.so.1.1, which trixie does not have at all, falls through to the sysroot entry that
# build_bindgen.py above relies on.  Direction matters: the hermetic binaries were built against
# bullseye, and libstdc++.so.6/glibc both guarantee backward compatibility, so trixie satisfies them
# - build_rust.py itself runs cargo and rustc with no LD_LIBRARY_PATH at all, which is the proof.
# The directory comes from ldconfig rather than a hardcoded /usr/lib/x86_64-linux-gnu, and it is the
# exact library whose version cmake cannot find, so the ordering is right on any multiarch layout.
native_stdcpp=$(ldconfig -p 2>/dev/null | awk '/libstdc\+\+\.so\.6 \(/{print $NF; exit}')
{ [ -n "$native_stdcpp" ] && [ -f "$native_stdcpp" ]; } || {
  echo "ERROR: ldconfig does not resolve libstdc++.so.6 - cannot order LD_LIBRARY_PATH so that cmake"
  echo "       gets the image libstdc++ (GLIBCXX_3.4.32) and cargo still reaches the sysroot's"
  echo "       libssl.so.1.1 (Ungoogled-rust #44 and #45 are the two failures this ordering avoids)."
  exit 1
}
export LD_LIBRARY_PATH="$(dirname "$native_stdcpp")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
echo "LD_LIBRARY_PATH=$LD_LIBRARY_PATH"
cmake --version | head -1
# --out-dir has to be ABSOLUTE.  The default is tempfile.TemporaryDirectory(), which is; a relative
# argument is not, and build_crubit.py then builds its paths from it without absolutising them:
# BuildCppDependencies does abseil_install_dir = os.path.join(out_dir, 'abseil-install') and
# SetUpCargoEnv does env['ABSL_INCLUDE_PATH'] = os.path.join(abseil_install_dir, 'include'), so crubit's
# build.rs harness (cargo/build/paths.rs get_env_paths, which panics on !path.exists()) evaluated that
# relative path against the *crate directory* and every _sys crate died:
#   thread 'main' panicked at cargo/build/paths.rs:62:17:
#   ERROR: Path 'third_party/rust-toolchain-intermediate/crubit-build/abseil-install/include'
#     specified in 'ABSL_INCLUDE_PATH' does not exist.
#   error: failed to run custom build command for `rs_bindings_from_cc_cc_ir_sys v0.0.0
#     (.../rust-toolchain-intermediate/crubit/cargo/rs_bindings_from_cc/cc_ir_sys)`   (#46)
# It is also why #45 and #46 logged doubled paths - abseil installed to
#   .../rust-toolchain-intermediate/crubit/third_party/rust-toolchain-intermediate/crubit-build/...
# because CheckoutGitRepo ends with os.chdir(<clone>), and BuildCrubit's one abspath() call (only for
# target_dir, not for the install dir) therefore resolved "third_party/..." inside the crubit clone.
# $PWD is build/src (the pushd at the top of this script), so this stays workspace-relative in the
# job's own terms while being an absolute path to build_crubit.py.  An explicit --out-dir is still worth
# having over the tempdir default: abseil's CMake tree and crubit's cargo target directory then live on
# /build next to the tree (63 GB free, per the stage-2 inventory) instead of the container's /tmp, and
# build_crubit_stamp can skip an up to date abseil on a re-run.
tools/rust/build_crubit.py --out-dir "$PWD/third_party/rust-toolchain-intermediate/crubit-build"

cp third_party/rust-toolchain/VERSION third_party/rust-toolchain/INSTALLED_VERSION
# build/src/third_party/rust-toolchain