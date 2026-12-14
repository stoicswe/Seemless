#!/usr/bin/env bash
# WP7.10b: unit test for DXMT's DXIL front-end selection and the Metal Shader
# Converter loader, against fake converter libraries (Apple's is never needed).
#   scripts/wp76/test-shader-frontend.sh [dxmt tree]   (default: build/wp76/src-clean/dxmt,
#                                                       built by build-dxmt-d3d12.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
D="${1:-$ROOT/build/wp76/src-clean/dxmt}"
O="$ROOT/build/wp76/test-shader-frontend"
[[ -f "$D/build-native/src/util/libutil.a" ]] || { echo "error: build $D first (scripts/wp76/build-dxmt-d3d12.sh)" >&2; exit 1; }
rm -rf "$O"; mkdir -p "$O/bundle" "$O/fake/D3DMetal.framework/Versions/A"

clang++ -std=c++20 -O1 -DDXMT_NATIVE=1 \
  -I"$D/src/d3d12" -I"$D/src/util" -I"$D/src" -I"$D/include/native/windows" -I"$D/include/native/directx12" -I"$D/include/native/directx" -I"$D/include" \
  "$ROOT/scripts/wp76/tests/shader_frontend_test.cpp" "$D/src/d3d12/d3d12_shader_frontend.cpp" \
  "$D/build-native/src/util/libutil.a" -o "$O/shader_frontend_test"

syms=(IRCompilerCreate IRCompilerDestroy IRCompilerSetEntryPointName IRCompilerSetGlobalRootSignature
      IRCompilerAllocCompileAndLink IRObjectCreateFromDXIL IRObjectDestroy IRObjectGetMetalLibBinary
      IRMetalLibBinaryCreate IRMetalLibBinaryDestroy IRMetalLibGetBytecodeSize IRMetalLibGetBytecode
      IRRootSignatureCreateFromDescriptor IRRootSignatureDestroy IRErrorGetCode IRErrorDestroy)
{ for s in "${syms[@]}"; do echo "void $s(void) {}"; done; } > "$O/fake-full.c"
{ for s in "${syms[@]:0:8}"; do echo "void $s(void) {}"; done; } > "$O/fake-partial.c"
clang -dynamiclib "$O/fake-full.c" -o "$O/fake/libmetalirconverter.dylib"
clang -dynamiclib "$O/fake-partial.c" -o "$O/fake/partial.dylib"
cp "$O/fake/libmetalirconverter.dylib" "$O/fake/D3DMetal.framework/Versions/A/libmetalirconverter.dylib"
ln -s "$O/fake/D3DMetal.framework/Versions/A/libmetalirconverter.dylib" "$O/fake/innocent-link.dylib"

t="$O/shader_frontend_test"
fail=0
run() { # run <name> <expect> <candidate path>
  local name="$1" expect="$2" path="$3"
  if out=$("$t" probe "$expect" "$path" 2>&1); then echo "ok   $name: $(echo "$out" | grep '^probe:')";
  else echo "FAIL $name:"; echo "$out" | sed 's/^/     /'; fail=1; fi
}
if out=$("$t" pure 2>&1); then echo "ok   pure: $(echo "$out" | tail -1)"; else echo "$out"; fail=1; fi
run "nothing there"               airconv-absent  "$O/nowhere/libmetalirconverter.dylib"
run "fake converter, all symbols" airconv-found   "$O/fake/libmetalirconverter.dylib"
run "fake converter, 8 symbols"   airconv-missing "$O/fake/partial.dylib"
run "copy inside D3DMetal"        airconv-refused "$O/fake/D3DMetal.framework/Versions/A/libmetalirconverter.dylib"
run "symlink into D3DMetal"       airconv-refused "$O/fake/innocent-link.dylib"
# The process-wide probe (next to the dylib, then /usr/local/lib): whatever
# is installed, DXIL stays on airconv at SM 6.1 until the compile path exists.
if out=$("$t" default 2>&1); then echo "ok   default search: $(echo "$out" | grep '^probe:')";
else echo "FAIL default search:"; echo "$out" | sed 's/^/     /'; fail=1; fi
[[ $fail == 0 ]] && echo "PASSED" || { echo "FAILED"; exit 1; }
