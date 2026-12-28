#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
revision=5175ceaa820525914125da80c504e23381326586  # GhostSplash 10.0.3
cache="$root/.tooling/splash-plan-$revision"
mkdir -p "$cache"
if [[ ! -f "$cache/.ready" ]]; then
  source_repo="$root/../GhostSplash"
  if ! git -C "$source_repo" cat-file -e "$revision^{commit}" 2>/dev/null; then
    source_repo="$cache/source.git"
    git init --bare -q "$source_repo"
    git -C "$source_repo" fetch --depth=1 https://github.com/Ghost233/GhostSplash.git "$revision"
  fi
  git -C "$source_repo" archive "$revision" | tar -x -C "$cache"
  touch "$cache/.ready"
fi
unset BUILD_DIR BUILD CONFIGURATION_BUILD_DIR MACOSX_DEPLOYMENT_TARGET ARCHS SDKROOT MAKEFLAGS
make -s -C "$cache" -j 4 build/engine/libsplash.a
out="$1"
mkdir -p "$out"
lib="$cache/build/engine/libsplash.a"
if [[ ! -x "$out/gmd-plan" || "$root/native/splash_memory.mm" -nt "$out/gmd-plan" || "$lib" -nt "$out/gmd-plan" ]]; then
  xcrun -sdk macosx clang++ -std=c++20 -arch arm64 -mmacosx-version-min=26.4 -fobjc-arc -O2 -I"$cache/runtime" \
    "$root/native/splash_memory.mm" "$lib" -framework Foundation -framework Metal -framework IOKit \
    -framework IOSurface -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -Wl,-dead_strip -o "$out/gmd-plan"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$out/gmd-plan"
fi
cp "$root/native/plan.py" "$cache/LICENSE" "$cache/THIRD_PARTY_NOTICES" "$out/"
