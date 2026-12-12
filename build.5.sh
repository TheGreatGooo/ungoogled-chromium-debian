#!/bin/bash
set -ex
CLANG_PATH=$WORKSPACE/build/src/third_party/llvm-build/Release+Asserts/bin
export CC=$CLANG_PATH/clang
export CXX=$CLANG_PATH/clang++
export AR=$CLANG_PATH/llvm-ar
export NM=$CLANG_PATH/llvm-nm
cat "flags.gn" "buildScript/ungoogled-chromium-debian-main/args.gn" | tee "build/src/out/Default/args.gn"
cd build/src
echo "9----------------------------------------------------------------"
# Stage 2 bootstraps gn into out/Default; a CIPD-provided tree has it in buildtools/linux64.
GN="${GN:-out/Default/gn}"
[ -x "$GN" ] || GN=buildtools/linux64/gn
[ -x "$GN" ] || { echo "ERROR: no gn found (looked for out/Default/gn and buildtools/linux64/gn) - stage 2 gn bootstrap failed"; exit 1; }
"$GN" gen out/Default --fail-on-unused-args
