# Locate the pinned LLVM-MinGW toolchain (docs/10 Q12). Source this file
# with ROOT set to the repo root; do not run it.
#
# The pin is the `llvm-mingw` line and its `#@asset` line in
# scripts/versions.lock. scripts/bootstrap.sh --fetch-llvm-mingw downloads
# and unpacks it; nothing else downloads it.
#
# After sourcing:
#   LLVM_MINGW_TAG     release tag (versions.lock `ref`)
#   LLVM_MINGW_ASSET   release asset file name
#   LLVM_MINGW_SHA256  the asset's SHA-256
#   LLVM_MINGW_URL     the asset's download URL
#   LLVM_MINGW_DIR     $LLVM_MINGW_HOME if set, else build/toolchains/<asset
#                      name without .tar.xz> (it may not exist yet)
#   LLVM_MINGW_OK      1 if $LLVM_MINGW_DIR/bin has the aarch64 clang, else 0

_lm_lock="$ROOT/scripts/versions.lock"
LLVM_MINGW_TAG="$(awk '$1 == "llvm-mingw" { print $3 }' "$_lm_lock")"
LLVM_MINGW_ASSET="$(awk '$1 == "#@asset" && $2 == "llvm-mingw" { print $3 }' "$_lm_lock")"
LLVM_MINGW_SHA256="$(awk '$1 == "#@asset" && $2 == "llvm-mingw" { print $4 }' "$_lm_lock")"
LLVM_MINGW_URL="https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_TAG/$LLVM_MINGW_ASSET"
LLVM_MINGW_DIR="${LLVM_MINGW_HOME:-$ROOT/build/toolchains/${LLVM_MINGW_ASSET%.tar.xz}}"
if [[ -x "$LLVM_MINGW_DIR/bin/aarch64-w64-mingw32-clang" ]]; then
  LLVM_MINGW_OK=1
else
  LLVM_MINGW_OK=0
fi
unset _lm_lock
