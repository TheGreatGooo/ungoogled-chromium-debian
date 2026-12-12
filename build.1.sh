#!/bin/bash
set -ex
# The Git SCM of the Ungoogled-* jobs must check out ungoogled-chromium into this workspace;
# this fork is cloned separately into buildScript/ by the jobs' first shell step. Pointing the
# SCM at this fork wipes utils/ and downloads.ini, and stage 1 then dies with the unhelpful
# "./utils/downloads.py: No such file or directory" after already destroying the workspace.
[ -f utils/downloads.py ] && [ -f downloads.ini ] || {
  echo "ERROR: $PWD is not an ungoogled-chromium checkout (no utils/downloads.py / downloads.ini)."
  echo "       Job Git SCM   -> ungoogled-chromium (http://strange.kudikala.lan:4000/opencode/ungoogled-chromium, master)"
  echo "       buildScript/  -> this fork (ungoogled-chromium-debian)"
  exit 1
}
git submodule update --init --recursive
rm -rf build/src build/domsubcache.tar.gz 
echo "1----------------------------------------------------------------"
mkdir -p build/download_cache
./utils/downloads.py retrieve -c build/download_cache -i downloads.ini
./utils/downloads.py unpack -c build/download_cache -i downloads.ini -- build/src
