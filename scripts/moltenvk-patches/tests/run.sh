#!/usr/bin/env bash
# Tests Avo's MoltenVK patches on the Mac's GPU, without Android:
# - spirv-cross/0001: leaves in the wind, drawn as games do (depth first, then colour
#   where the depth is equal), have no holes. The shaders are compiled as
#   they come from ANGLE and games, with their local variables, and optimized.
# - 0001: the pipeline cache UUID ends in the patches' checksum.
#
#   scripts/moltenvk-patches/tests/run.sh [renderer dir]
#
# Default: build/gfxstream (after scripts/build-gfxstream.sh). Needs glslc
# (brew install shaderc, or the NDK's shader-tools in PATH) and the Vulkan
# headers in build/gfxstream-src/headers (VULKAN_HEADERS names others).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
RENDERER="${1:-$ROOT/build/gfxstream}"
HEADERS="${VULKAN_HEADERS:-$ROOT/build/gfxstream-src/headers/include}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

command -v glslc >/dev/null || { echo "glslc is needed (brew install shaderc)" >&2; exit 1; }
clang -std=c11 -O1 -Wall -Wextra -Werror -I "$HEADERS" -o "$OUT/foliage_test" "$HERE/foliage_test.c"
export MVK_CONFIG_LOG_LEVEL=1
patches="$(cat "$HERE"/../*.patch "$HERE"/../spirv-cross/*.patch | shasum -a 256 | cut -c 1-8)"
failures=0
for level in O0 O; do
    for shader in depth_only.vert colour.vert colour.frag; do glslc "-$level" -o "$OUT/$shader.spv" "$HERE/$shader"; done
    if "$OUT/foliage_test" "$RENDERER/lib64/vulkan/libMoltenVK.dylib" \
        "$OUT/depth_only.vert.spv" "$OUT/colour.vert.spv" "$OUT/colour.frag.spv" >"$OUT/$level.out"; then
        echo "ok   shaders with -$level: $(tail -1 "$OUT/$level.out")"
    else
        echo "FAIL shaders with -$level: $(tail -1 "$OUT/$level.out")"
        failures=$((failures + 1))
    fi
done
uuid="$(sed -n 's/^pipeline cache UUID //p' "$OUT/O.out")"
if [[ "$uuid" == *"$patches" ]]; then
    echo "ok   pipeline cache UUID $uuid"
else
    echo "FAIL pipeline cache UUID $uuid does not end in $patches: apps would keep another build's shaders"
    failures=$((failures + 1))
fi
[[ $failures == 0 ]] || { echo "$failures failed"; exit 1; }
echo "all passed"
