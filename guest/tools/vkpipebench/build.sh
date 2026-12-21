#!/usr/bin/env bash
# Builds vkpipebench-x64.exe (and -arm64) into build/guest-tests with LLVM-MinGW
# and the mvk-vulkan-headers pin, like vktest. SPIR-V is in bench_spirv.h
# (./gen-spirv.sh regenerates it), so building needs no shader tools.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$ROOT/build/guest-tests"
TC="$(ls -d "$ROOT"/build/toolchains/llvm-mingw-*/bin 2>/dev/null | head -1)"
VKH="$ROOT/build/src/mvk-vulkan-headers/include"
[[ -x "$TC/x86_64-w64-mingw32-clang" ]] || { echo "error: no LLVM-MinGW; run scripts/bootstrap.sh --fetch-llvm-mingw" >&2; exit 1; }
[[ -f "$VKH/vulkan/vulkan.h" ]] || { echo "error: no Vulkan-Headers; run scripts/build-deps.sh fetch" >&2; exit 1; }
mkdir -p "$OUT"
for a in x86_64:x64 aarch64:arm64; do
  "$TC/${a%%:*}-w64-mingw32-clang" -O2 -Wall -Wextra -Wno-missing-field-initializers -Wno-unused-parameter \
    -I"$VKH" -I"$HERE" "$HERE/vkpipebench.c" -o "$OUT/vkpipebench-${a##*:}.exe"
  echo "built $OUT/vkpipebench-${a##*:}.exe"
done
