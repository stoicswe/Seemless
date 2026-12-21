#!/usr/bin/env bash
# Build vktest for Windows on the Mac (WP7.11): vktest-x64.exe (runs through the
# Venus ICD's ARM64EC half, as x64 games do) and vktest-arm64.exe.
# LLVM-MinGW from build/toolchains (scripts/bootstrap.sh --fetch-llvm-mingw; no
# Microsoft SDK or CRT, docs/10 Q12), Vulkan-Headers from the mvk-vulkan-headers
# pin (scripts/build-deps.sh moltenvk fetches it). vulkan-1.dll is loaded at run
# time, so there is no import library. Output: build/guest-tests/vktest-*.exe
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$ROOT/build/guest-tests"
TC="$(ls -d "$ROOT"/build/toolchains/llvm-mingw-*/bin 2>/dev/null | head -1)"
VKH="$ROOT/build/src/mvk-vulkan-headers/include"
[[ -x "$TC/x86_64-w64-mingw32-clang" ]] || { echo "error: no LLVM-MinGW; run scripts/bootstrap.sh --fetch-llvm-mingw" >&2; exit 1; }
[[ -f "$VKH/vulkan/vulkan.h" ]] || { echo "error: no Vulkan-Headers; run scripts/build-deps.sh moltenvk (fetches mvk-vulkan-headers)" >&2; exit 1; }
mkdir -p "$OUT"
for a in x86_64:x64 aarch64:arm64; do
  "$TC/${a%%:*}-w64-mingw32-clang" -O2 -Wall -Wextra -Wno-missing-field-initializers -Wno-unused-parameter \
    -I"$VKH" "$HERE/vktest.c" -o "$OUT/vktest-${a##*:}.exe" -luser32 -lgdi32
  echo "built $OUT/vktest-${a##*:}.exe"
done
