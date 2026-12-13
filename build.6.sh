#!/bin/bash
set -ex
cd build/src
CLANG_PATH=$WORKSPACE/build/src/third_party/llvm-build/Release+Asserts/bin
export CC=$CLANG_PATH/clang
export CXX=$CLANG_PATH/clang++
export AR=$CLANG_PATH/llvm-ar
export NM=$CLANG_PATH/llvm-nm
echo "10----------------------------------------------------------------"
# Preflight.  Stage 6 runs for hours, so spend one second on the failures that would waste them.
# A chrome build wants ~40 GB for out/Default (symbol_level=0) on top of the ~30 GB tree: the
# stage-2 inventory measured "197G 135G 63G /build" on k8s-chrome-node with nothing but the tree, so
# the floor below is a build that is certain to die of ENOSPC near the end.
[ -x "$CC" ] || { echo "ERROR: $CC is not executable - stage 3 did not extract llvm.tar.tz into third_party/llvm-build"; exit 1; }
[ -f out/Default/build.ninja ] || { echo "ERROR: out/Default/build.ninja missing - stage 5's gn gen never ran on this tree"; exit 1; }
"$CC" --version | head -1
ninja --version
free_gb=$(df -BG --output=avail /build | tail -1 | tr -dc '0-9')
echo "free on /build: ${free_gb}G (nproc=$(nproc))"
[ "${free_gb:-0}" -ge 30 ] || { echo "ERROR: only ${free_gb}G free on /build - remove stale workspaces before retrying"; exit 1; }
ninja -C out/Default chrome chromedriver chrome_sandbox
