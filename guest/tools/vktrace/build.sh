#!/bin/sh
# Builds the Vulkan trace layer for Windows guests (x64 only: Vulkan games
# are x64 programs under emulation) and its installer, with LLVM-MinGW:
#   build/guest-tests/vktrace-install.exe   (layer embedded)
# In the guest: `vktrace-install.exe` registers it for the user (HKCU
# implicit layer), `vktrace-install.exe uninstall` removes that; logs in
# C:\Users\Public\vktrace\<exe>-<pid>.log.
set -eu
repo=$(cd "$(dirname "$0")/../../.." && pwd)
here="$repo/guest/tools/vktrace"
out="$repo/build/guest-tests"
tmp="$repo/build/vktrace"
tc=$(ls -d "$repo"/build/toolchains/llvm-mingw-*/bin 2>/dev/null | head -1)
[ -n "$tc" ] || { echo "LLVM-MinGW missing: scripts/bootstrap.sh --fetch-llvm-mingw" >&2; exit 1; }
inc="$repo/build/src/mvk-vulkan-headers/include"
[ -d "$inc" ] || { echo "Vulkan headers missing: scripts/build-deps.sh fetch" >&2; exit 1; }
mkdir -p "$out" "$tmp"
cc="$tc/x86_64-w64-mingw32-clang"
"$cc" -O2 -Wall -shared -I"$inc" -o "$tmp/vktrace-x64.dll" "$here/vktrace_layer.c" "$here/vktrace.def"
(cd "$tmp" && xxd -i -n vktrace_x64_dll vktrace-x64.dll > vktrace_layer_dll.h)
"$cc" -O2 -Wall -I"$tmp" -o "$out/vktrace-install.exe" "$here/vktrace_install.c" -ladvapi32
for f in "$tmp/vktrace-x64.dll" "$out/vktrace-install.exe"; do
  bad=$("$tc/llvm-objdump" -p "$f" | awk '/DLL Name:/ {print $3}' | grep -v -i -E '^(kernel32|advapi32|user32|api-ms-win-.*)\.dll$' || true)
  [ -z "$bad" ] || { echo "$f imports a non-system DLL: $bad" >&2; exit 1; }
done
echo "built $out/vktrace-install.exe"
