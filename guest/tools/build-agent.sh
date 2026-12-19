#!/usr/bin/env bash
# Builds the guest agent for Windows ARM64 and stages the folder that
# `seemlessctl image build --agent <dir>` copies into the image (docs/06,
# WP4.2). guest/tools/build.sh wraps this into seemless-tools.iso (WP4.3).
#
#   guest/tools/build-agent.sh [--out <dir>] [--msvc]
#                                default out: build/guest-tools/agent
#
# Default (published builds): aarch64-pc-windows-gnullvm, linked by the
# LLVM-MinGW release pinned in scripts/versions.lock (docs/10 Q12, owner
# 2026-12-14): open-source runtime, no Microsoft CRT/SDK. Needs rustup's
# cargo, the gnullvm target and that toolchain (scripts/bootstrap.sh;
# `scripts/bootstrap.sh --fetch-llvm-mingw` downloads it with the owner's
# approval). LLVM_MINGW_HOME overrides where it is looked for.
#
# --msvc: optional local developer path, aarch64-pc-windows-msvc with
# cargo-xwin. Its FIRST build downloads Microsoft's CRT and Windows SDK into
# ~/Library/Caches/cargo-xwin with no licence prompt: running it is the
# acceptance of Microsoft's terms, so the owner runs it, never an automated
# session. Never publish an --msvc build (its version.txt rev ends "+msvc").
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT="$PWD"
OUT="$ROOT/build/guest-tools/agent"
MSVC=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --msvc) MSVC=1; shift ;;
    *) echo "usage: $0 [--out <dir>] [--msvc]" >&2; exit 2 ;;
  esac
done
# rustup's cargo and rustc (Homebrew's rustc has no Windows target: "can't
# find crate for `core`"), wherever rustup lives (scripts/lib/rust-env.sh).
source "$ROOT/scripts/lib/rust-env.sh"

rev="$(git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
git diff --quiet HEAD -- guest/agent proto 2>/dev/null || rev="$rev+dirty"
if (( MSVC )); then rev="$rev+msvc"; fi
export SEEMLESS_AGENT_REV="$rev"

# Run cargo from guest/agent: rustup picks the toolchain from the current
# directory's rust-toolchain.toml (pinned, with the Windows target), not
# from --manifest-path. From the repo root it used the default stable
# toolchain, which has no Windows target ("can't find crate for `core`").
if (( MSVC )); then
  TARGET=aarch64-pc-windows-msvc
  # Only the ARM64 CRT/SDK (cargo-xwin defaults to x86_64 too).
  export XWIN_ARCH="${XWIN_ARCH:-aarch64}"
  # Homebrew's LLVM provides clang-cl, lld-link and llvm-lib for cargo-xwin.
  if [[ -d /opt/homebrew/opt/llvm/bin ]]; then export PATH="/opt/homebrew/opt/llvm/bin:$PATH"; fi
  (cd guest/agent && "$CARGO" xwin build --target "$TARGET" --release -p svc -p session -p tools-setup)
else
  TARGET=aarch64-pc-windows-gnullvm
  source "$ROOT/scripts/lib/llvm-mingw.sh"
  if (( ! LLVM_MINGW_OK )); then
    echo "error: LLVM-MinGW $LLVM_MINGW_TAG not found in $LLVM_MINGW_DIR" >&2
    echo "       run scripts/bootstrap.sh --fetch-llvm-mingw (owner's approval: downloads $LLVM_MINGW_ASSET)" >&2
    exit 1
  fi
  if ! (cd guest/agent && rustup target list --installed 2>/dev/null) | grep -qx "$TARGET"; then
    echo "error: rust target $TARGET missing: (cd guest/agent && rustup target add $TARGET)" >&2
    exit 1
  fi
  # LLVM-MinGW's clang drives its lld. +crt-static (guest/agent/.cargo/
  # config.toml) links libunwind and the mingw-w64 runtime statically, so
  # the exes import only Windows' own DLLs.
  export PATH="$LLVM_MINGW_DIR/bin:$PATH"
  export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER="$LLVM_MINGW_DIR/bin/aarch64-w64-mingw32-clang"
  export CC_aarch64_pc_windows_gnullvm="$LLVM_MINGW_DIR/bin/aarch64-w64-mingw32-clang"
  export AR_aarch64_pc_windows_gnullvm="$LLVM_MINGW_DIR/bin/llvm-ar"
  (cd guest/agent && "$CARGO" build --target "$TARGET" --release -p svc -p session -p tools-setup)
fi

BIN="$ROOT/guest/agent/target/$TARGET/release"
# The guest must never need a DLL that Windows lacks (a clean Windows has
# no libunwind.dll, libc++.dll or VCRUNTIME140.dll): fail the build if an
# exe imports anything but Windows' own DLLs.
OBJDUMP="$(command -v llvm-objdump || true)"
if [[ -z "$OBJDUMP" && -x /opt/homebrew/opt/llvm/bin/llvm-objdump ]]; then OBJDUMP=/opt/homebrew/opt/llvm/bin/llvm-objdump; fi
if [[ -z "$OBJDUMP" ]]; then
  echo "error: llvm-objdump not found (LLVM-MinGW or Homebrew's llvm has it)" >&2
  exit 1
fi
SYSTEM_DLLS='^(api-ms-win-[a-z0-9-]+|kernel32|kernelbase|ntdll|user32|gdi32|advapi32|ws2_32|userenv|bcrypt|bcryptprimitives|secur32|shell32|shlwapi|ole32|oleaut32|combase|dwmapi|d3d11|dxgi|shcore|uxtheme|wtsapi32|powrprof|crypt32|rpcrt4|ucrtbase|synchronization|iphlpapi|imm32|version|winmm|setupapi|cfgmgr32|netapi32|propsys|windowscodecs|wevtapi)\.dll$'
for exe in seemless-agent-svc.exe seemless-agent.exe seemless-tools-setup.exe; do
  bad="$("$OBJDUMP" -p "$BIN/$exe" | sed -n 's/^ *DLL Name: //p' | grep -viE "$SYSTEM_DLLS" || true)"
  if [[ -n "$bad" ]]; then
    echo "error: $exe imports DLLs that are not part of Windows: $bad" >&2
    exit 1
  fi
done

mkdir -p "$OUT"
# seemless-tools-setup.exe installs the tools CD in a VM that has no agent
# yet (docs/06 "Installing tools without an agent"); install.cmd does not
# copy it into Program Files.
cp "$BIN/seemless-agent-svc.exe" "$BIN/seemless-agent.exe" "$BIN/seemless-tools-setup.exe" "$OUT/"
# cmd.exe wants CRLF; the repo keeps LF (as image/winpe does).
for f in install.cmd uninstall.cmd; do
  perl -pe 's/\r?\n/\r\n/' "guest/tools/agent/$f" > "$OUT/$f"
done
version="$(sed -n 's/^version = "\(.*\)"/\1/p' guest/agent/Cargo.toml | head -1)"
# The tools version: the agent's Hello build string without the binary
# name ("seemless-agent-svc 0.0.2 (rev)" -> "0.0.2 (rev)"). The host
# compares the two to decide whether a VM needs an update (WP4.3).
printf '%s (%s)\r\n' "$version" "$rev" > "$OUT/version.txt"
echo "staged in $OUT ($TARGET):"
ls -l "$OUT"
