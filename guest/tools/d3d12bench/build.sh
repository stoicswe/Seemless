#!/usr/bin/env bash
# Build the WP7.10c D3D12 bench programs (bench_scenes.h workload):
#   build/bench/guest/d3d12bench.exe   Windows ARM64, freestanding (no SDK/CRT)
#   build/bench/bin/d3d12benchhost     macOS arm64, dlopens a D3D12 dylib
# Needs `scripts/build-deps.sh vkd3d` (headers in build/prefix, sources in
# build/src), Homebrew llvm (clang, llvm-dlltool) and rustup's rust-lld,
# like guest/tools/d3d12test/build.sh. Run by `seemlessctl bench d3d12`.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
INC="$ROOT/build/prefix/include/vkd3d-proton"
DXN="$ROOT/build/src/directx-native"
OUT="$ROOT/build/bench"
GEN="$OUT/gen"
SHIM="$OUT/guest/shim"
LLVM="$(brew --prefix llvm)/bin"
LLD="$(ls ~/.rustup/toolchains/*/lib/rustlib/aarch64-apple-darwin/bin/rust-lld 2>/dev/null | head -1)"
[[ -f "$INC/vkd3d_d3d12.h" ]] || { echo "error: run scripts/build-deps.sh vkd3d first" >&2; exit 1; }
[[ -d "$ROOT/build/src/vkd3d-proton-npt/tests/shaders" ]] || { echo "error: vkd3d-proton source missing (scripts/build-deps.sh fetch)" >&2; exit 1; }
[[ -x "$LLD" ]] || { echo "error: rust-lld not found (rustup toolchain)" >&2; exit 1; }
mkdir -p "$GEN" "$SHIM" "$OUT/bin"
python3 -I "$HERE/extract-shaders.py" "$ROOT/build/src/vkd3d-proton-npt" "$GEN/bench_shaders.h" >/dev/null

# Guest: LLP64 shadow of vkd3d_windows.h, as in d3d12test.
sed -e 's/^typedef long INT64;/typedef long long INT64;/' \
    -e 's/^typedef unsigned long UINT64;/typedef unsigned long long UINT64;/' \
    -e 's/^typedef long LONG_PTR;/typedef long long LONG_PTR;/' \
    -e 's/^typedef unsigned long ULONG_PTR;/typedef unsigned long long ULONG_PTR;/' \
    "$INC/vkd3d_windows.h" > "$SHIM/vkd3d_windows.h"
grep -q 'typedef unsigned long long ULONG_PTR;' "$SHIM/vkd3d_windows.h" || { echo "error: LLP64 shim failed" >&2; exit 1; }
: > "$SHIM/stdlib.h"; : > "$SHIM/string.h"
"$LLVM/llvm-dlltool" -m arm64 -d "$HERE/kernel32.def" -l "$OUT/guest/kernel32.lib"
for d in d3d12 dxgi; do
  "$LLVM/llvm-dlltool" -m arm64 -d "$ROOT/guest/tools/d3d12test/$d.def" -l "$OUT/guest/$d.lib"
done
"$LLVM/clang" --target=aarch64-pc-windows-gnu -U_WIN32 -U_WIN64 -ffreestanding -fno-builtin \
  -fno-stack-protector -fno-stack-check -mno-stack-arg-probe -O2 -Wall -Wno-unused-function -Wno-macro-redefined \
  -I"$SHIM" -I"$INC" -I"$HERE" -I"$GEN" -c "$HERE/d3d12bench.c" -o "$OUT/guest/d3d12bench.o"
"$LLD" -flavor link -nologo -subsystem:console -entry:start -nodefaultlib -machine:arm64 \
  -out:"$OUT/guest/d3d12bench.exe" "$OUT/guest/d3d12bench.o" \
  "$OUT/guest/kernel32.lib" "$OUT/guest/d3d12.lib" "$OUT/guest/dxgi.lib"
echo "built $OUT/guest/d3d12bench.exe"

# Host: the same workload, dlopening the backend.
clang -std=gnu11 -O2 -g -mmacosx-version-min=26.0 -Wall -Wno-unused-function \
  -I"$INC" -I"$DXN/include" -I"$DXN/src" -I"$HERE" -I"$GEN" \
  "$ROOT/scripts/d3d12-host/d3d12benchhost.c" "$DXN/src/dxn_event_kqueue.c" "$DXN/src/dxn_log.c" \
  -o "$OUT/bin/d3d12benchhost"
echo "built $OUT/bin/d3d12benchhost"
