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
# gn, checked the way the actions find it.  Build tools that shell out to gn look for it at the DEPS path
# first and only then fall back to $PATH - v8's metagen does exactly that (v8/tools/metagen/
# compile_flags.py, _find_gn: "<source-root>/buildtools/<plat>/gn", else shutil.which("gn"), and metagen
# passes --source-root ../../).  DEPS installs that path from CIPD ('src/buildtools/linux64':
# gn/gn/linux-${{arch}} at Var('gn_version'), condition host_os == "linux" and non_git_source), and
# build.2.sh's prune step empties it (utils/prune_binaries.py CONTINGENT_PATHS 'buildtools/linux64/'),
# leaving metagen to run whatever gn the agent has on PATH.  That is what happened in Ungoogled-6 #109,
# 18 839 / 57 881 targets in, on an action whose command line is only python:
#   [metagen] `gn desc .../out/tmp79wv3v1k //v8:v8_base_without_compiler(//build/toolchain/linux/unbundle:default)` failed (exit 1). Is the target part of that toolchain's build?
#   ERROR at //.gn:480:5: Assignment had no effect.
#     You set the variable "allow_circular_includes_from_allowlist" here and it was unused before it went
#     out of scope.
# //.gn:479-481 at this tag really does assign that variable and never read it again, and gn's
# unused-value check is done while parsing, so it depends on the gn BUILD: what stage 5's
# out/Default/gn accepted for these very args.gn, the agent's gn refused.  Every normal chromium checkout
# has one gn for both gen and desc; make this tree the same instead of finding out 18 000 targets late.
echo "gn on PATH (what actions fall back to): $(command -v gn || echo none)"
for g in buildtools/linux64/gn out/Default/gn; do
  [ -x "$g" ] && echo "$g: $("$g" --version)" || echo "MISSING: $g"
done
[ -x buildtools/linux64/gn ] || { echo "ERROR: no buildtools/linux64/gn.  Actions that resolve gn by path"
  echo "       (v8 metagen) then use whatever the agent has on PATH, and that is Ungoogled-6 #109."
  echo "       stage 2 copies its bootstrap gn (out/Default/gn) there."; exit 1; }
[ "$(buildtools/linux64/gn --version)" = "$(out/Default/gn --version)" ] \
  || echo "WARNING: buildtools/linux64/gn and out/Default/gn are not the same gn - gn desc inside actions" \
         "and stage 5's gn gen would disagree about the same //.gn"
# ... and shadow the agent's gn for the actions that call it as plain "gn" instead of resolving the DEPS
# path. #147 showed what was waiting there: /usr/bin/gn, Debian's package at version 1000, against this
# tree's pin gn_version = git_revision:4df39f484f1f49f5c7f6264adc88d27811cb7b00 (== 2616, what the
# bootstrap built and stage 5 ran). Prepending a directory that contains only gn changes nothing else.
export PATH="$PWD/buildtools/linux64:$PATH"
echo "gn now resolves to: $(command -v gn) $(gn --version)"
# The tint source generator (third_party/dawn/tools/generate-sources-gn.py) execs dawn's vendored go
# binary itself, so that go inherits THIS shell's environment.  Left alone it writes its build and module
# caches under $HOME, which is whatever the Jenkins agent happens to have, and it may reach for the
# network mid-action.  All four pinned here instead:
#   GOPROXY=off        - measured unnecessary: cmd/gen/sources imports only stdlib and in-module packages
#                        (reproduced off this hub with GOPROXY=off + empty HOME: rc=0 in 21 s, 27 files).
#                        So if a future generator does need a module, say so here in one line
#                        ("module lookup disabled by GOPROXY=off") instead of retrying a proxy that may
#                        not resolve - see the stage-2 egress table.
#   GOTOOLCHAIN=local  - same reasoning for the `go` directive in dawn's go.mod: fail loudly rather than
#                        have an action download a different toolchain into the build.
export GOCACHE="$PWD/.gocache" GOPATH="$PWD/.gopath" GOPROXY=off GOTOOLCHAIN=local
go_bin="third_party/dawn/tools/golang/linux$(case $(uname -m) in x86_64) echo -amd64;; aarch64) echo -arm64;; *) echo -amd64;; esac)/bin/go"
if [ -x "$go_bin" ]; then "$go_bin" version; else
  echo "WARNING: no $go_bin - tint's generate-sources-gn.py will fail on its first action; stage 2"
  echo "         installs it from the 'tools/golang/linux-*' cipd entry in third_party/dawn/DEPS."
fi
free_gb=$(df -BG --output=avail /build | tail -1 | tr -dc '0-9')
echo "free on /build: ${free_gb}G (nproc=$(nproc))"
[ "${free_gb:-0}" -ge 30 ] || { echo "ERROR: only ${free_gb}G free on /build - remove stale workspaces before retrying"; exit 1; }
# One dry run, then the real build.  ninja reports a missing build input in about a second but stops at
# the FIRST one, and each retry costs a chain: #103 was gperf, #104 was
#   ninja: error: '../../third_party/devtools-frontend/src/third_party/esbuild/esbuild', needed by
#     'gen/third_party/devtools-frontend/src/front_end/third_party/lighthouse/report/report.js',
#     missing and no known rule to make it
# With -k 0 ninja keeps planning past the first error, so -n (plan, execute nothing) lists every edge
# whose input is neither present nor producible - the whole "-lite tarball carries no host binaries"
# class in one 20-second run instead of one per chain.  The errors go to stderr while a dry run echoes
# ~1.5 M command lines on stdout, hence "2>&1 >/dev/null" (stderr into the pipe, stdout discarded).
missing=$(ninja -C out/Default -n -k 0 chrome chromedriver chrome_sandbox 2>&1 >/dev/null \
          | grep "missing and no known rule to make it" | sed 's/^ninja: error: //' | sort -u)
if [ -n "$missing" ]; then
  echo "ERROR: build inputs missing from the tree - stage 2 must supply them (CIPD host tools, see the"
  echo "       '--- DEPS host tools (CIPD)' block):"
  printf '%s\n' "$missing"
  exit 1
fi
ninja -C out/Default chrome chromedriver chrome_sandbox
