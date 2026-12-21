#!/usr/bin/env bash
# Fetch and build the host stack (docs/02 "Building the host stack").
#
# Usage:
#   scripts/build-deps.sh fetch                 # fetch every source in versions.lock
#   scripts/build-deps.sh [component ...]       # build components in order
#   scripts/build-deps.sh all                   # libraries, then angle epoxy dxmt virgl libtpms swtpm qemu moltenvk vkd3d kosmickrisp
#   scripts/build-deps.sh --force <component>   # rebuild even if stamped done
#
# Layout (all gitignored):
#   build/src/<name>      sources checked out at the pinned SHA
#   build/prefix          install root: bin/ lib/ libexec/ share/
#   build/logs/<step>.log full output of each step
#   build/stamps/<name>   marks a finished component
#
# Recipe follows UTM's Triton build notes (docs/11). Deviations are marked
# DEVIATION and listed in docs/spikes/S1-host-stack-build.md.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
SRC="$BUILD/src"
PREFIX="$BUILD/prefix"
LOGS="$BUILD/logs"
STAMPS="$BUILD/stamps"
LOCK="$ROOT/scripts/versions.lock"
mkdir -p "$SRC" "$PREFIX" "$LOGS" "$STAMPS"

BREW="$(brew --prefix)"
LLVM15="$(brew --prefix llvm@15)"
ANGLE_INC="$SRC/webkit-angle/Source/ThirdParty/ANGLE/include"
ANGLE_LIB="$PREFIX/ANGLE.xcarchive/Products/usr/local/lib"
JOBS="$(sysctl -n hw.ncpu)"

# Seemless supports macOS 26 and later (docs/01 D10). Without this, clang
# defaults to the build machine's SDK version and the binaries refuse to run
# on older systems. ANGLE sets its own target (see build_angle).
export MACOSX_DEPLOYMENT_TARGET=26.0

export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$BREW/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

# Libraries that ship inside Seemless.app (glib, OpenSSL, ...) and everything
# linking them (libtpms, swtpm, QEMU) build "hermetically": pkg-config sees
# only build/prefix and the macOS SDK's own .pc files (zlib, libffi), never
# Homebrew's bottles, which on a newer macOS need that newer macOS (docs/10
# L1). CMake likewise ignores the Homebrew prefix. Homebrew still provides
# the build tools (meson, ninja, cmake, autotools, pkg-config).
SDK_PC="$(pkg-config --variable pc_path pkg-config | tr ':' '\n' | grep '/Library/Homebrew/os/mac/pkgconfig/' | head -1)"
hermetic() { env PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig${SDK_PC:+:$SDK_PC}" "$@"; }
CMAKE_HERMETIC=(-DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
  "-DCMAKE_INSTALL_NAME_DIR=$PREFIX/lib" -DCMAKE_OSX_ARCHITECTURES=arm64
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 "-DCMAKE_IGNORE_PREFIX_PATH=$BREW" -DBUILD_SHARED_LIBS=ON)

# Python build-time modules (virglrenderer's gallium codegen needs PyYAML).
# A private venv keeps the system/Homebrew Python untouched.
VENV="$BUILD/venv"
# mako/markupsafe/packaging: Mesa's code generators (KosmicKrisp, WP7.11).
PY_REQS=(pyyaml==6.0.3 mako==1.4.3 markupsafe==3.0.4 packaging==26.4)
if [[ ! -x "$VENV/bin/python3" ]] || ! "$VENV/bin/python3" -c 'import yaml, mako, packaging' 2>/dev/null; then
  python3 -m venv "$VENV"
  "$VENV/bin/python3" -m pip install --quiet --disable-pip-version-check "${PY_REQS[@]}"
fi

export PATH="$PREFIX/bin:$VENV/bin:$PATH"

FORCE=0

log()  { printf '\033[1m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# run <logname> <cmd...>: run a step, keep full output in build/logs.
run() {
  local name="$1"; shift
  log "  $name  (log: build/logs/$name.log)"
  if ! "$@" >"$LOGS/$name.log" 2>&1; then
    tail -40 "$LOGS/$name.log" >&2
    die "step '$name' failed; full log: $LOGS/$name.log"
  fi
}

lock_field() { # lock_field <name> <1=url|2=ref|3=sha>
  awk -v n="$1" -v f="$2" '$1 == n { print $(f+1); found=1 } END { if (!found) exit 1 }' "$LOCK" \
    || die "'$1' not in versions.lock"
}

# fetch <name> [sparse paths...]: shallow fetch of exactly the pinned SHA.
fetch() {
  local name="$1"; shift
  local url sha dir
  url="$(lock_field "$name" 1)"; sha="$(lock_field "$name" 3)"; dir="$SRC/$name"
  if [[ -d "$dir/.git" ]] && [[ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" == "$sha" ]]; then
    log "fetch $name: already at ${sha:0:12}"; return
  fi
  log "fetch $name @ ${sha:0:12}"
  rm -rf "$dir"; mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$url"
  if (( $# > 0 )); then
    git -C "$dir" sparse-checkout set --no-cone "${@}"
    run "fetch-$name" git -C "$dir" fetch --depth 1 --filter=blob:none origin "$sha"
  else
    run "fetch-$name" git -C "$dir" fetch --depth 1 origin "$sha"
  fi
  run "checkout-$name" git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
  if [[ -f "$dir/.gitmodules" ]]; then
    run "submodules-$name" git -C "$dir" submodule update --init --recursive --depth 1
  fi
}

done_already() { [[ $FORCE == 0 && -f "$STAMPS/$1" ]] && log "$1: done (stamp), skipping" ; }
stamp() { git -C "$SRC/$2" rev-parse HEAD >"$STAMPS/$1"; log "$1: done"; }

# apply_patches <name>: apply every patches/<name>/*.patch to $SRC/<name>,
# idempotently. Skips a patch already applied (so a re-run or a skipped fetch is
# safe); fails loudly if a patch no longer matches the pinned source. Patches
# are small, upstream-ready fixes kept with the source (CLAUDE.md).
apply_patches() {
  local name="$1"; local dir="$SRC/$name"; local pdir="$ROOT/patches/$name" p
  [[ -d "$pdir" ]] || return 0
  for p in "$pdir"/*.patch; do
    [[ -e "$p" ]] || continue
    if git -C "$dir" apply --reverse --check "$p" >/dev/null 2>&1; then
      log "patch ${name}/$(basename "$p"): already applied"
    elif git -C "$dir" apply --check "$p" >/dev/null 2>&1; then
      run "patch-${name}-$(basename "$p" .patch)" git -C "$dir" apply "$p"
    else
      die "patch ${name}/$(basename "$p") does not apply to pinned $name"
    fi
  done
}

# ------------------------------------------------------------------ libraries
# P1 (owner 2026-11-24): the libraries QEMU and swtpm link, from pinned
# source for macOS 26.0, so the release app runs on macOS 26 (docs/10 L1).

build_pcre2() {
  done_already pcre2 && return
  fetch pcre2
  local s="$SRC/pcre2"
  # No JIT: glib falls back to the interpreter, and the hardened runtime
  # would need com.apple.security.cs.allow-jit for MAP_JIT.
  run pcre2-cmake hermetic cmake -S "$s" -B "$s/build" -G Ninja "${CMAKE_HERMETIC[@]}" \
    -DPCRE2_BUILD_PCRE2_8=ON -DPCRE2_BUILD_PCRE2_16=OFF -DPCRE2_BUILD_PCRE2_32=OFF \
    -DPCRE2_SUPPORT_JIT=OFF -DPCRE2_BUILD_PCRE2GREP=OFF -DPCRE2_BUILD_TESTS=OFF -DPCRE2_SUPPORT_LIBBZ2=OFF \
    -DPCRE2_SUPPORT_LIBZ=OFF -DPCRE2_SUPPORT_LIBEDIT=OFF -DPCRE2_SUPPORT_LIBREADLINE=OFF
  run pcre2-install cmake --build "$s/build" --target install
  stamp pcre2 pcre2
}

build_glib() {
  done_already glib && return
  fetch glib; fetch gvdb; fetch proxy-libintl
  local s="$SRC/glib" w
  # Meson subprojects from our pinned checkouts; never download.
  w="$(awk -F' *= *' '$1 == "revision" { print $2 }' "$s/subprojects/gvdb.wrap")"
  [[ "$w" == "$(lock_field gvdb 3)" ]] || die "glib's gvdb.wrap names $w, versions.lock pins another"
  rm -rf "$s/subprojects/gvdb" "$s/subprojects/proxy-libintl-0.5"
  rsync -a --exclude .git "$SRC/gvdb/" "$s/subprojects/gvdb/"
  rsync -a --exclude .git "$SRC/proxy-libintl/" "$s/subprojects/proxy-libintl-0.5/"
  run glib-setup hermetic meson setup --wipe "$s/build" "$s" --buildtype=release --wrap-mode=nodownload \
    -Dtests=false -Dintrospection=disabled -Dman-pages=disabled -Ddocumentation=false \
    -Dsysprof=disabled -Dnls=disabled -Dlibmount=disabled -Dselinux=disabled -Dxattr=false \
    -Dglib_debug=disabled -Dinstalled_tests=false "--prefix=$PREFIX" --libdir=lib
  run glib-install meson install -C "$s/build"
  stamp glib glib
}

build_jsonglib() {
  done_already jsonglib && return
  fetch json-glib
  local s="$SRC/json-glib"
  run jsonglib-setup hermetic meson setup --wipe "$s/build" "$s" --buildtype=release --wrap-mode=nodownload \
    -Dintrospection=disabled -Dtests=false -Dgtk_doc=disabled -Dman=false -Dnls=disabled \
    "--prefix=$PREFIX" --libdir=lib
  run jsonglib-install meson install -C "$s/build"
  stamp jsonglib json-glib
}

build_openssl() {
  done_already openssl && return
  fetch openssl
  ( cd "$SRC/openssl"
    run openssl-configure ./Configure darwin64-arm64-cc shared no-tests no-docs \
      "--prefix=$PREFIX" --libdir=lib --openssldir="$PREFIX/etc/ssl" -mmacosx-version-min=26.0
    run openssl-make make -j"$JOBS"
    run openssl-install make install_sw )
  stamp openssl openssl
}

build_slirp() {
  done_already slirp && return
  fetch libslirp
  local s="$SRC/libslirp"
  run slirp-setup hermetic meson setup --wipe "$s/build" "$s" --buildtype=release --wrap-mode=nodownload \
    "--prefix=$PREFIX" --libdir=lib
  run slirp-install meson install -C "$s/build"
  stamp slirp libslirp
}

build_png() {
  done_already png && return
  fetch libpng
  local s="$SRC/libpng"
  run png-cmake hermetic cmake -S "$s" -B "$s/build" -G Ninja "${CMAKE_HERMETIC[@]}" \
    -DPNG_STATIC=OFF -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DPNG_FRAMEWORK=OFF
  run png-install cmake --build "$s/build" --target install
  stamp png libpng
}

build_jpeg() {
  done_already jpeg && return
  fetch libjpeg-turbo
  local s="$SRC/libjpeg-turbo"
  run jpeg-cmake hermetic cmake -S "$s" -B "$s/build" -G Ninja "${CMAKE_HERMETIC[@]}" \
    -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=OFF -DWITH_TESTS=OFF -DWITH_TOOLS=OFF
  run jpeg-install cmake --build "$s/build" --target install
  stamp jpeg libjpeg-turbo
}

build_pixman() {
  done_already pixman && return
  fetch pixman
  local s="$SRC/pixman"
  run pixman-setup hermetic meson setup --wipe "$s/build" "$s" --buildtype=release --wrap-mode=nodownload \
    -Dtests=disabled -Ddemos=disabled -Dgtk=disabled -Dlibpng=disabled "--prefix=$PREFIX" --libdir=lib
  run pixman-install meson install -C "$s/build"
  stamp pixman pixman
}

LIBS=(pcre2 glib jsonglib openssl slirp png jpeg pixman)

# ------------------------------------------------------------------ components

build_angle() {
  done_already angle && return
  fetch webkit-angle /Source/ThirdParty/ANGLE/ /Configurations/ /Tools/ccache/
  # DEVIATIONS for Xcode 27 (UTM's notes predate it):
  # - MACOSX_DEPLOYMENT_TARGET=12.0, not 11.0: Xcode 27 rejects < 12.0.
  #   Not 14.0 or our real minimum of 26.0: WebKit's CommonBase.xcconfig then
  #   adds -D_LIBCPP_ENABLE_ASSERTIONS, which the macOS 27 SDK's libc++
  #   rejects. A 12.0 build runs on 26+, which is all we need.
  # - GCC_TREAT_WARNINGS_AS_ERRORS=NO: the newer clang flags
  #   -Wshift-count-overflow in src/common/bitset_utils.h inside a branch
  #   that is dead for 64-bit sets.
  ( cd "$SRC/webkit-angle/Source/ThirdParty/ANGLE"
    run angle-archive xcodebuild archive \
      -archivePath "$PREFIX/ANGLE" -scheme ANGLE -sdk macosx -arch arm64 \
      -configuration Release WEBCORE_LIBRARY_DIR=/usr/local/lib \
      NORMAL_UMBRELLA_FRAMEWORKS_DIR="" CODE_SIGNING_ALLOWED=NO \
      MACOSX_DEPLOYMENT_TARGET=12.0 GCC_TREAT_WARNINGS_AS_ERRORS=NO )
  [[ -d "$ANGLE_LIB" ]] || die "ANGLE archive has no $ANGLE_LIB"
  stamp angle webkit-angle
}

build_epoxy() {
  done_already epoxy && return
  fetch libepoxy
  local s="$SRC/libepoxy"
  run epoxy-setup meson setup --wipe "$s/build" "$s" "-Dc_args=-I$ANGLE_INC" \
    -Degl=yes -Dx11=false -Dtests=false "--prefix=$PREFIX"
  run epoxy-install meson install -C "$s/build"
  stamp epoxy libepoxy
}

# DXMT (D3c, WP7.10): D3D11 + DXGI + D3D12 in one native umbrella,
# libdxmt-native.dylib. UTM's pin + the patches/dxmt-d3d12 series (upstream
# 3Shain/dxmt's D3D12 merged in, native port, guest fixes, Metal 4
# submission, Apple's Metal Shader Converter as the DXIL front end; see
# docs/spikes/WP7.6-d3d12-metal4.md) + D3D12 headers generated from
# Microsoft DirectX-Headers. The series stacks, so the tree is reset to the
# pin and the whole series applied in order. Apple's converter header
# (/usr/local/include/metal_irconverter/, versions.lock
# `metal-shader-converter`) is a build-time input; without it DXIL runs on
# airconv at SM 6.1. vkd3d-proton (`vkd3d` below) stays as the per-VM
# fallback D3D12.
build_dxmt() {
  done_already dxmt && return
  [[ -x "$LLVM15/bin/clang" ]] || die "LLVM 15 missing: brew install llvm@15"
  xcrun metal --version >/dev/null 2>&1 || die "no Metal Toolchain: xcodebuild -downloadComponent MetalToolchain"
  fetch dxmt
  fetch directx-headers
  local s="$SRC/dxmt" p
  git -C "$s" reset -q --hard
  git -C "$s" clean -fdq -e build-native -e subprojects
  for p in "$ROOT"/patches/dxmt-d3d12/*.patch; do
    git -C "$s" apply --whitespace=nowarn --check "$p" 2>/dev/null \
      || die "patch dxmt-d3d12/$(basename "$p") does not apply to pinned dxmt"
    run "patch-dxmt-d3d12-$(basename "$p" .patch)" git -C "$s" apply --whitespace=nowarn "$p"
  done
  run dxmt-headers python3 -I "$ROOT/scripts/wp76/gen-d3d12-headers.py" "$SRC/directx-headers" "$s/include/native/directx12"
  if [[ -f /usr/local/include/metal_irconverter/metal_irconverter.h ]]; then
    log "dxmt: building with Apple's Metal Shader Converter header (DXIL front end, SM 6.6)"
  else
    log "dxmt: no /usr/local/include/metal_irconverter/metal_irconverter.h: DXIL stays on airconv (SM 6.1)"
  fi
  run dxmt-setup meson setup --wipe "$s/build-native" "$s" \
    "-Dnative_llvm_path=$LLVM15" -Denable_d3d12=true --buildtype=release "--prefix=$PREFIX"
  run dxmt-build ninja -C "$s/build-native"
  run dxmt-install meson install -C "$s/build-native"
  nm -gU "$PREFIX/lib/libdxmt-native.dylib" | grep -q " _D3D12CreateDevice$" \
    || die "libdxmt-native.dylib has no D3D12CreateDevice (patches/dxmt-d3d12 not applied?)"
  stamp dxmt dxmt
}

build_virgl() {
  done_already virgl && return
  fetch virglrenderer
  apply_patches virglrenderer
  local s="$SRC/virglrenderer"
  # Native arm64 only. DEVIATION: UTM also builds an x86_64 render server and
  # fuses both with lipo; that slice exists only for the optional D3DMetal
  # backend (docs/04) and is skipped here.
  run virgl-setup meson setup --wipe "$s/build-arm64" "$s" \
    "-Dc_args=-I$ANGLE_INC" -Dvenus=true -Dneptune=true \
    -Drender-server-worker=process -Dcheck-gl-errors=false \
    "--pkg-config-path=$PKG_CONFIG_PATH" "--prefix=$PREFIX"
  run virgl-install meson install -C "$s/build-arm64"
  stamp virgl virglrenderer
}

build_libtpms() {
  done_already libtpms && return
  fetch libtpms
  ( cd "$SRC/libtpms"
    # OpenSSL from build/prefix (build_openssl), not Homebrew's.
    run libtpms-autogen hermetic ./autogen.sh "--prefix=$PREFIX" --with-openssl --with-tpm2 \
      "CPPFLAGS=-I$PREFIX/include" "LDFLAGS=-L$PREFIX/lib"
    run libtpms-make make -j"$JOBS"
    run libtpms-install make install )
  stamp libtpms libtpms
}

build_swtpm() {
  done_already swtpm && return
  fetch swtpm
  # 0001: swtpm_cert and swtpm_localca (and their libtasn1/gmp checks) only with gnutls.
  # Without gnutls, swtpm_cert/swtpm_localca's certificate tools are not
  # built; Seemless runs only `swtpm socket`.
  # --disable-tests: the tests are never run here, and enabling them makes
  # configure require expect, GNU gawk and socat (GitHub's runners lack the
  # last two; docs/ci-plan.md).
  apply_patches swtpm
  ( cd "$SRC/swtpm"
    run swtpm-autogen hermetic ./autogen.sh "--prefix=$PREFIX" --with-openssl --without-seccomp --without-gnutls --disable-tests \
      "CPPFLAGS=-I$PREFIX/include" "LDFLAGS=-L$PREFIX/lib"
    run swtpm-make make -j"$JOBS"
    run swtpm-install make install )
  stamp swtpm swtpm
}

build_qemu() {
  done_already qemu && return
  fetch qemu
  apply_patches qemu   # 0001: ui/seemless display backend (docs/04, D4); 0002: hvf RAS regs (hibernate resume); 0003: virtio-serial close (tools update hang); 0004: nvme model/firmware-rev, 0005: virt x-hypervisor-vendor-id (physical PC identity); 0006: guest input only on the seemless-input monitor, input-barrier off (real input only)
  local s="$SRC/qemu"
  mkdir -p "$s/build"
  ( cd "$s/build"
    # Hermetic: links only build/prefix and the macOS SDK (docs/10 L1).
    # Features Seemless does not use are off, so their libraries are not in
    # the app (owner, 2026-11-24, option A; docs/02 "Building the host
    # stack"): gnutls (TLS for VNC/migration, LUKS), SDL (-display sdl),
    # libusb (USB host passthrough), zstd (qcow2/migration compression).
    run qemu-configure hermetic ../configure \
      "--extra-cflags=-I$ANGLE_INC" "--extra-ldflags=-L$ANGLE_LIB" \
      "--prefix=$PREFIX" --target-list=aarch64-softmmu \
      --disable-gnutls --disable-nettle --disable-gcrypt --disable-sdl --disable-sdl-image \
      --disable-libusb --disable-zstd
    run qemu-make make -j"$JOBS"
    run qemu-install make install )
  stamp qemu qemu
}

# MoltenVK from source with patches/moltenvk (S8 H3/H4). Built with its own
# Xcode projects; External/ is filled from our pinned checkouts instead of
# fetchDependencies (which would also clone demo-only repos) or the CMake
# build (whose CPM downloads itself). Installs lib/libMoltenVK.dylib, which
# vkd3d-proton loads directly (no Vulkan loader).
MVK_DEPS=(mvk-cereal mvk-vulkan-headers mvk-spirv-cross mvk-spirv-tools mvk-spirv-headers)
build_moltenvk() {
  done_already moltenvk && return
  fetch moltenvk
  local n; for n in "${MVK_DEPS[@]}"; do fetch "$n"; done
  apply_patches moltenvk
  local s="$SRC/moltenvk" ext="$SRC/moltenvk/External"
  mkdir -p "$ext"
  ln -sfn "$SRC/mvk-cereal" "$ext/cereal"
  ln -sfn "$SRC/mvk-vulkan-headers" "$ext/Vulkan-Headers"
  ln -sfn "$SRC/mvk-spirv-cross" "$ext/SPIRV-Cross"
  # SPIRV-Tools gets MoltenVK's pre-generated headers unpacked into it, so copy.
  rm -rf "$ext/SPIRV-Tools"
  rsync -a --exclude .git "$SRC/mvk-spirv-tools/" "$ext/SPIRV-Tools/"
  rsync -a --exclude .git "$SRC/mvk-spirv-headers/" "$ext/SPIRV-Tools/external/spirv-headers/"
  unzip -o -q -d "$ext/SPIRV-Tools" "$s/Templates/spirv-tools/build.zip"
  rm -rf "$ext/SPIRV-Tools/__MACOSX"
  # arm64 only; deployment target 26.0 (D10).
  local xc=(-destination generic/platform=macOS -configuration Release ARCHS=arm64
            ONLY_ACTIVE_ARCH=NO MACOSX_DEPLOYMENT_TARGET=26.0)
  ( cd "$s"
    SKIP_PACKAGING=Y run moltenvk-extdeps xcodebuild build -project ExternalDependencies.xcodeproj \
      -scheme ExternalDependencies-macOS -derivedDataPath External/build/Intermediates/macOS "${xc[@]}"
    run moltenvk-extdeps-package env SKIP_PACKAGING= PROJECT_DIR=. CONFIGURATION=Release bash -c \
      '. ./Scripts/create_ext_lib_xcframeworks.sh && . ./Scripts/package_ext_libs_finish.sh'
    run moltenvk-build xcodebuild build -project MoltenVKPackaging.xcodeproj \
      -scheme "MoltenVK Package (macOS only)" "${xc[@]}" )
  local dylib="$s/Package/Release/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib"
  [[ -f "$dylib" ]] || die "MoltenVK build produced no $dylib"
  mkdir -p "$PREFIX/lib"
  cp "$dylib" "$PREFIX/lib/libMoltenVK.dylib"
  install_name_tool -id "@rpath/libMoltenVK.dylib" "$PREFIX/lib/libMoltenVK.dylib"
  stamp moltenvk moltenvk
}

# vkd3d-proton (osy neptune fork) as the NPT_D3D12_LIBRARY_PATH backend
# (WP7.5): lib/libvkd3d-proton-d3d12.dylib (+ d3d12core), on MoltenVK.
build_vkd3d() {
  done_already vkd3d && return
  fetch vkd3d-proton-npt
  fetch directx-native
  apply_patches vkd3d-proton-npt
  local s="$SRC/vkd3d-proton-npt" b="$BUILD/vkd3d-npt-build" rev dxmt_rev
  # Meson wrap: use our pinned checkout, never download (--wrap-mode=nodownload).
  rev="$(awk -F' = ' '$1 == "revision" { print $2 }' "$s/subprojects/directx-native.wrap")"
  [[ "$rev" == "$(lock_field directx-native 3)" ]] \
    || die "vkd3d-proton-npt's directx-native.wrap names $rev, versions.lock pins another"
  # patches/vkd3d-proton-npt/0002 signals DXMT-created events with our copy of
  # directx-native; that is only safe while both pin the same revision.
  if [[ -f "$SRC/dxmt/subprojects/directx-native.wrap" ]]; then
    dxmt_rev="$(awk -F' = ' '$1 == "revision" { print $2 }' "$SRC/dxmt/subprojects/directx-native.wrap")"
    [[ "$dxmt_rev" == "$rev" ]] \
      || die "DXMT pins directx-native $dxmt_rev but vkd3d-proton-npt pins $rev (see patch 0002)"
  fi
  rm -rf "$s/subprojects/directx-native"
  rsync -a --exclude .git "$SRC/directx-native/" "$s/subprojects/directx-native/"
  local m="-mmacosx-version-min=26.0"
  run vkd3d-setup meson setup --wipe "$b" "$s" --buildtype=release --wrap-mode=nodownload \
    -Denable_tests=false -Denable_extras=false --native-file "$s/build-widl.txt" \
    "-Dc_args=$m" "-Dcpp_args=$m" "-Dc_link_args=$m" "-Dcpp_link_args=$m" "--prefix=$PREFIX"
  run vkd3d-install meson install -C "$b"
  stamp vkd3d vkd3d-proton-npt
}

# KosmicKrisp, Mesa's Vulkan driver on Metal: lib/libvulkan_kosmickrisp.dylib,
# the default driver of virglrenderer's Venus (WP7.11, D22; QEMUCommand sets
# VKR_VULKAN_LIBRARY_PATH from the VM's "Vulkan driver"). Carries
# patches/mesa/*.patch. Its OpenCL kernels are compiled at build time by
# mesa_clc, which needs LLVM + clang (Homebrew's llvm, a build tool only:
# nothing of it is linked into the driver), libclc and SPIRV-LLVM-Translator
# (built here from the pins). SPIRV-Tools is linked statically from the pin
# MoltenVK uses; zstd is off. Everything private goes to build/kk-deps, so
# build/prefix gets the driver alone.
KK_DEPS=(spirv-llvm-translator spirv-headers mvk-spirv-tools mvk-spirv-headers)
build_kosmickrisp() {
  done_already kosmickrisp && return
  fetch mesa
  local n; for n in "${KK_DEPS[@]}"; do fetch "$n"; done
  fetch llvm-libclc /libclc/ /cmake/
  apply_patches mesa
  local L="$BREW/opt/llvm/bin" K="$BUILD/kk-deps" b="$BUILD/kk-build" m="-mmacosx-version-min=26.0"
  [[ -x "$L/llvm-config" ]] || die "KosmicKrisp needs Homebrew's llvm (brew install llvm) as a build tool"
  local llvm_dir; llvm_dir="$("$L/llvm-config" --cmakedir)"
  rm -rf "$K" "$b"; mkdir -p "$K"
  local cm=(-G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$K" -DCMAKE_INSTALL_LIBDIR=lib
            -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DBUILD_SHARED_LIBS=OFF)
  # 1. SPIRV-Tools, static (Mesa links it into the driver).
  run kk-spirv-tools-setup cmake -S "$SRC/mvk-spirv-tools" -B "$b/spirv-tools" "${cm[@]}" \
    "-DSPIRV-Headers_SOURCE_DIR=$SRC/mvk-spirv-headers" -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON \
    -DSPIRV_WERROR=OFF -DSPIRV_TOOLS_BUILD_STATIC=ON "-DCMAKE_IGNORE_PREFIX_PATH=$BREW"
  run kk-spirv-tools-install ninja -C "$b/spirv-tools" install
  # 2. SPIRV-LLVM-Translator (static) against the SPIRV-Headers it pins.
  run kk-translator-setup cmake -S "$SRC/spirv-llvm-translator" -B "$b/translator" "${cm[@]}" \
    "-DLLVM_DIR=$llvm_dir" -DLLVM_SPIRV_INCLUDE_TESTS=OFF \
    "-DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR=$SRC/spirv-headers"
  run kk-translator-install ninja -C "$b/translator" install
  # 3. libclc per target. Needs Homebrew clang (Apple's has no SPIR-V target)
  #    and llvm-ar/ranlib (Apple's silently write empty bitcode archives).
  local a; for a in spirv32 spirv64; do
    run "kk-libclc-$a-setup" cmake -S "$SRC/llvm-libclc/libclc" -B "$b/libclc-$a" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$K" \
      "-DCMAKE_C_COMPILER=$L/clang" "-DCMAKE_CXX_COMPILER=$L/clang++" "-DCMAKE_CLC_COMPILER=$L/clang" \
      "-DCMAKE_AR=$L/llvm-ar" "-DCMAKE_RANLIB=$L/llvm-ranlib" \
      "-DCMAKE_CLC_COMPILER_AR=$L/llvm-ar" "-DCMAKE_CLC_COMPILER_RANLIB=$L/llvm-ranlib" \
      "-DLLVM_DIR=$llvm_dir" "-DLLVM_DEFAULT_TARGET_TRIPLE=$a-unknown-unknown" "-DLLVM_SPIRV=$K/bin/llvm-spirv"
    run "kk-libclc-$a" ninja -C "$b/libclc-$a"
  done
  # LLVM 23's libclc installs no pkg-config file and uses new names; give
  # Mesa the layout it expects.
  mkdir -p "$K/share/clc" "$K/lib/pkgconfig"
  cp "$b/libclc-spirv32/spirv32-unknown-unknown/libclc.spv" "$K/share/clc/spirv-mesa3d-.spv"
  cp "$b/libclc-spirv64/spirv64-unknown-unknown/libclc.spv" "$K/share/clc/spirv64-mesa3d-.spv"
  printf '%s\n' "prefix=$K" 'libexecdir=${prefix}/share/clc' 'Name: libclc' \
    "Description: libclc spirv32/spirv64 ($(lock_field llvm-libclc 2))" 'Version: 23.1.5' 'Cflags:' 'Libs:' \
    >"$K/lib/pkgconfig/libclc.pc"
  # 4. Mesa, KosmicKrisp only. pkg-config sees only build/kk-deps. The
  #    build-time tool mesa_clc links Homebrew's static LLVM, which needs
  #    zstd: that directory alone goes on the search path (the driver has
  #    zstd off; the otool check below catches any leak).
  local zl="-L$BREW/opt/zstd/lib"
  ( cd "$SRC/mesa"
    PATH="$VENV/bin:$L:$BREW/opt/bison/bin:$PATH" PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$K/lib/pkgconfig" \
      run kk-mesa-setup meson setup "$b/mesa" --buildtype=release "--prefix=$b/install" \
        -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dplatforms=macos -Dglx=disabled -Degl=disabled \
        -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Dllvm=enabled -Dshared-llvm=disabled \
        -Dzstd=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
        "-Dc_args=$m" "-Dcpp_args=$m" "-Dobjc_args=$m" "-Dc_link_args=$m $zl" "-Dcpp_link_args=$m $zl"
    PATH="$VENV/bin:$L:$BREW/opt/bison/bin:$PATH" run kk-mesa-install ninja -C "$b/mesa" install )
  local dylib="$b/install/lib/libvulkan_kosmickrisp.dylib"
  [[ -f "$dylib" ]] || die "KosmicKrisp build produced no $dylib"
  if otool -L "$dylib" | tail -n +3 | grep -v -E '^\s+(/usr/lib/|/System/)'; then
    die "libvulkan_kosmickrisp.dylib links a library outside the system (above)"
  fi
  mkdir -p "$PREFIX/lib"
  cp "$dylib" "$PREFIX/lib/libvulkan_kosmickrisp.dylib"
  install_name_tool -id "@rpath/libvulkan_kosmickrisp.dylib" "$PREFIX/lib/libvulkan_kosmickrisp.dylib"
  stamp kosmickrisp mesa
}

ORDER=("${LIBS[@]}" angle epoxy dxmt virgl libtpms swtpm qemu moltenvk vkd3d kosmickrisp)

# ------------------------------------------------------------------ main
(( $# > 0 )) || { sed -n '2,17p' "$0"; exit 0; }
if [[ "$1" == "--force" ]]; then FORCE=1; shift; fi

if [[ "$1" == fetch ]]; then
  fetch webkit-angle /Source/ThirdParty/ANGLE/ /Configurations/ /Tools/ccache/
  for n in pcre2 glib gvdb proxy-libintl json-glib openssl libslirp libpng libjpeg-turbo pixman \
           libepoxy dxmt virglrenderer libtpms swtpm qemu moltenvk "${MVK_DEPS[@]}" \
           vkd3d-proton-npt directx-native directx-headers mesa "${KK_DEPS[@]}"; do fetch "$n"; done
  fetch llvm-libclc /libclc/ /cmake/
  exit 0
fi
[[ "$1" == all ]] && set -- "${ORDER[@]}"
for c in "$@"; do
  declare -F "build_$c" >/dev/null || die "unknown component '$c' (known: ${ORDER[*]})"
  log "== $c"
  "build_$c"
done
