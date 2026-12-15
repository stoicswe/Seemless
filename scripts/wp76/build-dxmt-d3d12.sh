#!/usr/bin/env bash
# WP7.10a: build DXMT with its D3D12 into one native umbrella dylib, in its
# own prefix (build/wp76/prefix), never touching build/src or build/prefix.
#
#   UTM's DXMT pin (versions.lock `dxmt`)
#   + patches/dxmt-d3d12/*.patch   (upstream 3Shain/dxmt `dxmt-upstream`
#     merged in, conflicts resolved, native D3D12 port; see the patch header
#     comments marked WP7.10a and docs/spikes/WP7.6-d3d12-metal4.md §7)
#   + D3D12 headers generated from Microsoft DirectX-Headers (`directx-headers`)
#   → build/wp76/prefix/lib/libdxmt-native.dylib (D3D11 + DXGI + D3D12)
#
# Needs Xcode with the Metal Toolchain (DEVELOPER_DIR), LLVM 15, meson, ninja.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
W="$ROOT/build/wp76"
SRC="$W/src-clean"
PREFIX="$W/prefix"
LOGS="$W/logs"
LOCK="$ROOT/scripts/versions.lock"
mkdir -p "$SRC" "$PREFIX" "$LOGS"
export MACOSX_DEPLOYMENT_TARGET=26.0
: "${DEVELOPER_DIR:=$(ls -d /Applications/Xcode*.app/Contents/Developer 2>/dev/null | head -1)}"
export DEVELOPER_DIR
LLVM15="$(brew --prefix llvm@15)"

die() { echo "error: $*" >&2; exit 1; }
lock() { awk -v n="$1" -v f="$2" '$1 == n { print $(f + 1) }' "$LOCK"; }
xcrun metal --version >/dev/null 2>&1 || die "no Metal Toolchain: xcodebuild -downloadComponent MetalToolchain"

fetch() { # fetch <lock name> <dir> [submodules]
  local url sha dir="$2"
  url="$(lock "$1" 1)"; sha="$(lock "$1" 3)"
  [[ -n "$sha" ]] || die "$1 not in versions.lock"
  if [[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" == "$sha" ]]; then echo "fetch $1: at ${sha:0:12}"; return; fi
  echo "fetch $1 @ ${sha:0:12}"
  rm -rf "$dir"; git init -q "$dir"; git -C "$dir" remote add origin "$url"
  git -C "$dir" fetch -q --depth 1 origin "$sha"
  git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [[ "${3:-}" == submodules ]] && git -C "$dir" submodule update -q --init --recursive --depth 1
  return 0
}

fetch dxmt "$SRC/dxmt" submodules
fetch directx-headers "$SRC/directx-headers"
fetch directx-native "$SRC/directx-native"

D="$SRC/dxmt"
wrap_rev="$(awk -F' = ' '$1 == "revision" { print $2 }' "$D/subprojects/directx-native.wrap")"
[[ "$wrap_rev" == "$(lock directx-native 3)" ]] || die "dxmt's directx-native.wrap names $wrap_rev, versions.lock another"
rm -rf "$D/subprojects/directx-native"; cp -R "$SRC/directx-native" "$D/subprojects/directx-native"

# The series stacks (0002 edits lines 0001 added), so start from the pin each
# time instead of checking patches one by one. This tree is the script's own.
git -C "$D" reset -q --hard
git -C "$D" clean -fdq -e build-native -e subprojects/directx-native
for p in "$ROOT"/patches/dxmt-d3d12/*.patch; do
  git -C "$D" apply --whitespace=nowarn "$p" || die "$(basename "$p") does not apply to the dxmt pin"
  echo "patch $(basename "$p"): ok"
done
python3 -I "$ROOT/scripts/wp76/gen-d3d12-headers.py" "$SRC/directx-headers" "$D/include/native/directx12"

meson setup --wipe "$D/build-native" "$D" "-Dnative_llvm_path=$LLVM15" -Denable_d3d12=true \
  --buildtype=release --wrap-mode=nodownload "--prefix=$PREFIX" >"$LOGS/dxmt-d3d12-setup.log" 2>&1 \
  || die "meson setup failed: $LOGS/dxmt-d3d12-setup.log"
ninja -C "$D/build-native" >"$LOGS/dxmt-d3d12-build.log" 2>&1 || die "build failed: $LOGS/dxmt-d3d12-build.log"
meson install -C "$D/build-native" >"$LOGS/dxmt-d3d12-install.log" 2>&1 || die "install failed: $LOGS/dxmt-d3d12-install.log"
nm -gU "$PREFIX/lib/libdxmt-native.dylib" | grep -q " _D3D12CreateDevice$" || die "no D3D12CreateDevice export"
nm -gU "$PREFIX/lib/libdxmt-native.dylib" | grep -q " _npt_d3d12_dxil_shader_model$" || die "no npt_d3d12_dxil_shader_model export"
echo "built $PREFIX/lib/libdxmt-native.dylib (D3D11 + DXGI + D3D12)"
# WP7.10b part 2: Apple's Metal Shader Converter header is a build-time
# input (metal_irconverter.h from Apple's package, version pinned in
# scripts/versions.lock). Without it the converter path compiles out and
# DXIL runs on airconv at SM 6.1.
if [[ -f /usr/local/include/metal_irconverter/metal_irconverter.h ]]; then
  v=$(awk '/define IR_VERSION_(MAJOR|MINOR|PATCH)/ {printf "%s%s", sep, $3; sep="."}' /usr/local/include/metal_irconverter/ir_version.h)
  echo "Metal Shader Converter path: built against metal_irconverter.h $v"
else
  echo "note: /usr/local/include/metal_irconverter/metal_irconverter.h not found: DXIL stays on airconv (SM 6.1)"
fi

# --virgl (WP7.10b): virglrenderer from its pin + patches/virglrenderer/*.patch
# into build/wp76/virgl-prefix, for guest tests while VMs run from
# build/prefix. Use it with QEMU's environment:
#   DYLD_LIBRARY_PATH=build/wp76/virgl-prefix/lib
#   RENDER_SERVER_EXEC_PATH=build/wp76/virgl-prefix/libexec/virgl_render_server
if [[ "${1:-}" == "--virgl" ]]; then
  VP="$W/virgl-prefix"; V="$SRC/virglrenderer"
  fetch virglrenderer "$V"
  git -C "$V" reset -q --hard; git -C "$V" clean -fdq -e build-arm64
  for p in "$ROOT"/patches/virglrenderer/*.patch; do
    git -C "$V" apply "$p" || die "$(basename "$p") does not apply to the virglrenderer pin"
    echo "patch virglrenderer/$(basename "$p"): ok"
  done
  [[ -x "$ROOT/build/venv/bin/python3" ]] || die "no build/venv (run scripts/build-deps.sh once; gallium codegen needs PyYAML)"
  ( export PATH="$ROOT/build/venv/bin:$PATH"
    PCP="$ROOT/build/prefix/lib/pkgconfig:$(brew --prefix)/lib/pkgconfig"
    meson setup --wipe "$V/build-arm64" "$V" "-Dc_args=-I$ROOT/build/src/webkit-angle/Source/ThirdParty/ANGLE/include" \
      -Dvenus=true -Dneptune=true -Drender-server-worker=process -Dcheck-gl-errors=false \
      "--pkg-config-path=$PCP" "--prefix=$VP" ) >"$LOGS/virgl-setup.log" 2>&1 || die "virgl setup failed: $LOGS/virgl-setup.log"
  ( export PATH="$ROOT/build/venv/bin:$PATH"; ninja -C "$V/build-arm64" && meson install -C "$V/build-arm64" ) \
    >"$LOGS/virgl-build.log" 2>&1 || die "virgl build failed: $LOGS/virgl-build.log"
  echo "built $VP (libvirglrenderer + virgl_render_server)"
fi
