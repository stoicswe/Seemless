#!/bin/sh
# Builds Khronos' Vulkan loader (vulkan-1.dll) for x64 Windows with
# LLVM-MinGW, from the `vulkan-loader` pin in scripts/versions.lock against
# the `mvk-vulkan-headers` pin (same Vulkan version):
#   build/guest-tests/vkloader-x64/vulkan-1.dll
# Why: Windows on ARM's own vulkan-1.dll is ARM64X; x64 hooking code that
# follows its x64 entry stubs (Ubisoft's in-game overlay) writes x64 jumps
# into its ARM64 code and the game crashes. Beside an x64 game this loader
# is plain x64, as on a PC. It finds the guest's Venus driver the same way
# (the display adapter's VulkanDriverName). patches/vulkan-loader/0001 makes it
# hand x64 programs x64 entry stubs for the ARM64EC driver's functions, so
# hooks (Ubisoft's overlay again) land on x64 code.
set -eu
repo=$(cd "$(dirname "$0")/../../.." && pwd)
src="$repo/build/src/vulkan-loader"
hdr="$repo/build/src/mvk-vulkan-headers"
b="$repo/build/vkloader-x64"
out="$repo/build/guest-tests/vkloader-x64"
tc=$(ls -d "$repo"/build/toolchains/llvm-mingw-*/bin 2>/dev/null | head -1)
[ -n "$tc" ] || { echo "LLVM-MinGW missing: scripts/bootstrap.sh --fetch-llvm-mingw" >&2; exit 1; }
sha=$(awk '$1 == "vulkan-loader" { print $4 }' "$repo/scripts/versions.lock")
[ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" = "$sha" ] \
  || { echo "build/src/vulkan-loader is not at the pinned $sha (fetch it)" >&2; exit 1; }
# Local patches (patches/vulkan-loader/, in order), applied once onto the pin.
for pf in "$repo"/patches/vulkan-loader/*.patch; do
  [ -e "$pf" ] || continue
  if git -C "$src" apply --reverse --check "$pf" 2>/dev/null; then continue; fi
  git -C "$src" apply "$pf" || { echo "patch does not apply: $pf" >&2; exit 1; }
done
[ -d "$hdr/include/vulkan" ] || { echo "Vulkan headers missing: scripts/build-deps.sh fetch" >&2; exit 1; }
cat > "$b.toolchain.cmake" <<TC
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR AMD64)
set(CMAKE_C_COMPILER $tc/x86_64-w64-mingw32-clang)
set(CMAKE_CXX_COMPILER $tc/x86_64-w64-mingw32-clang++)
set(CMAKE_RC_COMPILER $tc/x86_64-w64-mingw32-windres)
set(CMAKE_ASM_COMPILER $tc/x86_64-w64-mingw32-clang)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
TC
# The pinned headers as a CMake package in a private prefix (never Homebrew's).
hp="$b-headers"
rm -rf "$b" "$hp"
cmake -S "$hdr" -B "$b-headers-build" -G Ninja -DCMAKE_INSTALL_PREFIX="$hp" -DVULKAN_HEADERS_ENABLE_MODULE=OFF \
  >"$b.headers.log" 2>&1 && cmake --install "$b-headers-build" >>"$b.headers.log" 2>&1 \
  || { tail -20 "$b.headers.log" >&2; exit 1; }
cmake -S "$src" -B "$b" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$b.toolchain.cmake" \
  -DVulkanHeaders_DIR="$hp/share/cmake/VulkanHeaders" -DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew \
  -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DUSE_GAS=ON \
  -DCMAKE_SHARED_LINKER_FLAGS="-static -static-libgcc" >"$b.configure.log" 2>&1 \
  || { tail -30 "$b.configure.log" >&2; exit 1; }
grep -q "VulkanHeaders_DIR:[A-Z]*=$hp/" "$b/CMakeCache.txt" \
  || { echo "the loader build did not take the pinned Vulkan headers" >&2; exit 1; }
ninja -C "$b" >"$b.build.log" 2>&1 || { tail -30 "$b.build.log" >&2; exit 1; }
mkdir -p "$out"
dll=$(find "$b" -name 'vulkan-1.dll' | head -1)
[ -n "$dll" ] || { echo "no vulkan-1.dll built" >&2; exit 1; }
cp "$dll" "$out/vulkan-1.dll"
bad=$("$tc/llvm-objdump" -p "$out/vulkan-1.dll" | awk '/DLL Name:/ {print $3}' \
  | grep -v -i -E '^(kernel32|advapi32|user32|gdi32|cfgmgr32|ole32|shlwapi|api-ms-win-.*)\.dll$' || true)
[ -z "$bad" ] || { echo "vulkan-1.dll imports a non-system DLL: $bad" >&2; exit 1; }
echo "built $out/vulkan-1.dll ($(wc -c < "$out/vulkan-1.dll" | tr -d ' ') bytes)"
