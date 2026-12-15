#!/usr/bin/env bash
# Builds the Zen bench guest program (seemlessctl bench zen):
#   build/bench/guest/zenbench.exe   Windows ARM64, GDI, no Microsoft CRT/SDK
# with the pinned LLVM-MinGW toolchain (scripts/bootstrap.sh --fetch-llvm-mingw).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
CC="$(ls "$ROOT"/build/toolchains/llvm-mingw-*/bin/aarch64-w64-mingw32-clang 2>/dev/null | head -1)"
[[ -x "$CC" ]] || { echo "error: no LLVM-MinGW; run scripts/bootstrap.sh --fetch-llvm-mingw" >&2; exit 1; }
OUT="$ROOT/build/bench/guest"
mkdir -p "$OUT"
"$CC" -municode -mwindows -O2 -Wall -Wextra -o "$OUT/zenbench.exe" "$HERE/zenbench.c" -luser32 -lgdi32
echo "built $OUT/zenbench.exe"
