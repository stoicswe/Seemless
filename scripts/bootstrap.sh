#!/usr/bin/env bash
# Check that this Mac has the tools Seemless needs.
#
# Usage: scripts/bootstrap.sh [--strict] [--fetch-llvm-mingw]
#
# Tools are grouped by the milestone that first needs them. By default only
# tools needed now (M0 scaffolding) are fatal; the rest are reported with the
# command that fixes them. --strict makes every missing tool fatal.
#
# By default this script only checks. It never installs anything or edits
# your shell configuration, because installs are the owner's decision.
# The one exception is asked for by name: --fetch-llvm-mingw downloads the
# LLVM-MinGW release pinned in scripts/versions.lock (the published guest
# agent's toolchain, docs/10 Q12), checks its SHA-256 and unpacks it into
# build/toolchains/. Run it only with the owner's approval.

set -uo pipefail

STRICT=0
FETCH_LLVM_MINGW=0
for arg in "$@"; do
  case "$arg" in
    --strict) STRICT=1 ;;
    --fetch-llvm-mingw) FETCH_LLVM_MINGW=1 ;;
    *) echo "usage: $0 [--strict] [--fetch-llvm-mingw]" >&2; exit 2 ;;
  esac
done

fatal=0
warn=0

ok()   { printf '  \033[32mok\033[0m    %-22s %s\n' "$1" "$2"; }
bad()  { # name, detail, fix, required(1/0)
  if [[ "$4" == 1 || "$STRICT" == 1 ]]; then
    printf '  \033[31mFAIL\033[0m  %-22s %s\n' "$1" "$2"; fatal=$((fatal+1))
  else
    printf '  \033[33mwarn\033[0m  %-22s %s\n' "$1" "$2"; warn=$((warn+1))
  fi
  [[ -n "$3" ]] && printf '        %-22s fix: %s\n' "" "$3"
}
section() { printf '\n%s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------- host
section "Host"
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  bad "platform" "$(uname -sm)" "Seemless needs an Apple silicon Mac" 1
else
  ok "platform" "arm64, $(sysctl -n machdep.cpu.brand_string)"
fi
osv="$(sw_vers -productVersion)"
if (( ${osv%%.*} >= 26 )); then
  ok "macOS" "$osv (minimum 26, docs/01 D10)"
else
  bad "macOS" "$osv" "Seemless requires macOS 26 or later" 1
fi
mem_gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))
if (( mem_gb < 16 )); then
  bad "memory" "${mem_gb} GB" "16 GB or more recommended (docs/10 R13)" 0
else
  ok "memory" "${mem_gb} GB"
fi
pcores=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo "?")
ok "performance cores" "$pcores (default vCPU count, docs/02)"

# ---------------------------------------------------------------- M0: required now
section "Needed now (scaffolding, Swift package, agent logic tests)"
devdir="$(xcode-select -p 2>/dev/null || true)"
if [[ "$devdir" == */CommandLineTools* ]]; then
  # swift builds kit with the Command Line Tools, but the app needs Xcode:
  # they lack SwiftUI's macro plugins ("plugin for module 'SwiftUIMacros'
  # not found"). xcode-select -p honours DEVELOPER_DIR.
  bad "Xcode" "the selected developer directory is the Command Line Tools ($devdir)" \
    "export DEVELOPER_DIR=/Applications/<Xcode>.app/Contents/Developer, or: sudo xcode-select -s /Applications/<Xcode>.app" 1
elif [[ -n "$devdir" ]] && have xcodebuild; then
  ok "Xcode" "$(xcodebuild -version 2>/dev/null | head -1) at $devdir"
else
  bad "Xcode" "not found" "install Xcode, then: sudo xcode-select -s /Applications/Xcode.app" 1
fi
if have swift; then
  sv=$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p' | head -1)
  if [[ "${sv%%.*}" -ge 6 ]]; then ok "swift" "$sv"; else bad "swift" "${sv:-unknown}" "Swift 6 or newer (Xcode 16+)" 1; fi
else
  bad "swift" "not found" "install Xcode" 1
fi

# Rust: the agent cross-compiles to Windows, which needs rustup-managed
# toolchains. A Homebrew `cargo` earlier on PATH ignores rust-toolchain.toml
# and rustup targets, so detect that case explicitly. rustup may live in
# ~/.cargo/bin (rustup.rs) or in Homebrew's keg (GitHub's runners).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ORIG_PATH="$PATH"
CARGO_ENV="${CARGO:-}"; unset CARGO
source "$ROOT/scripts/lib/rust-env.sh"
if [[ -n "$RUSTUP_CARGO" ]]; then
  ok "rustup" "$("$RUSTUP_BIN/rustup" --version 2>/dev/null | head -1) in $RUSTUP_BIN"
  first_cargo=$(PATH="$ORIG_PATH" command -v cargo || true)
  if [[ -n "$first_cargo" && ! "$first_cargo" -ef "$RUSTUP_CARGO" ]]; then
    bad "cargo on PATH" "$first_cargo shadows rustup's cargo" \
      "put $RUSTUP_BIN before it in PATH, or 'brew uninstall rust'. Seemless scripts find rustup's cargo themselves (scripts/lib/rust-env.sh)" 0
  else
    ok "cargo on PATH" "${first_cargo:-none (Seemless scripts use $RUSTUP_CARGO)}"
  fi
elif have rustup; then
  bad "rustup" "$(command -v rustup) has no cargo proxy beside it" "reinstall rustup from https://rustup.rs or 'brew install rustup'" 1
else
  bad "rustup" "not found" "install from https://rustup.rs" 1
fi
[[ -n "$CARGO_ENV" ]] && CARGO="$CARGO_ENV"

# ---------------------------------------------------------------- M0 spikes / M1: host stack build
section "Needed for S1 (building QEMU and the graphics stack)"
for t in meson ninja cmake pkg-config git; do
  if have "$t"; then ok "$t" "$("$t" --version 2>&1 | head -1)"; else bad "$t" "not found" "brew install $t" 0; fi
done
LLVM15="$(brew --prefix llvm@15 2>/dev/null)"
if [[ -n "$LLVM15" && -x "$LLVM15/bin/clang" ]]; then
  ok "llvm@15" "$LLVM15 (DXMT needs exactly LLVM 15)"
else
  bad "llvm@15" "not found" "brew install llvm@15  (DXMT needs exactly major version 15)" 0
fi
if xcrun -f metal >/dev/null 2>&1; then
  ok "Metal toolchain" "$(xcrun -f metal)"
else
  bad "Metal toolchain" "not found" "xcodebuild -downloadComponent MetalToolchain" 0
fi
if /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
  ok "Rosetta" "available (only the optional D3DMetal backend needs it)"
else
  bad "Rosetta" "not installed" "softwareupdate --install-rosetta  (optional: D3DMetal only)" 0
fi

# ---------------------------------------------------------------- M4: guest agent
section "Needed for M4 (guest agent for Windows on ARM)"
# The published agent is built with LLVM-MinGW for aarch64-pc-windows-gnullvm
# (docs/10 Q12): no Microsoft CRT/SDK. cargo-xwin (MSVC target) is an
# optional local developer path only.
source "$ROOT/scripts/lib/llvm-mingw.sh"
if (( FETCH_LLVM_MINGW )) && (( ! LLVM_MINGW_OK )); then
  tc="$(dirname "$LLVM_MINGW_DIR")"; dl="$tc/.download"
  mkdir -p "$dl"
  printf '  fetch %s\n        from %s\n' "$LLVM_MINGW_ASSET" "$LLVM_MINGW_URL"
  if curl -fL --progress-bar --retry 3 -o "$dl/$LLVM_MINGW_ASSET.part" "$LLVM_MINGW_URL"; then
    got="$(shasum -a 256 "$dl/$LLVM_MINGW_ASSET.part" | awk '{print $1}')"
    if [[ "$got" == "$LLVM_MINGW_SHA256" ]]; then
      mv "$dl/$LLVM_MINGW_ASSET.part" "$dl/$LLVM_MINGW_ASSET"
      rm -rf "$LLVM_MINGW_DIR"
      tar -xJf "$dl/$LLVM_MINGW_ASSET" -C "$tc" && rm -f "$dl/$LLVM_MINGW_ASSET"
    else
      rm -f "$dl/$LLVM_MINGW_ASSET.part"
      printf '  \033[31mSHA-256 mismatch\033[0m: got %s, versions.lock pins %s\n' "$got" "$LLVM_MINGW_SHA256"
    fi
  else
    printf '  \033[31mdownload failed\033[0m\n'
  fi
  source "$ROOT/scripts/lib/llvm-mingw.sh"
fi
# Ask inside guest/agent: the target belongs to the toolchain pinned there,
# not to rustup's default toolchain.
installed_targets="$(have rustup && cd "$ROOT/guest/agent" && rustup target list --installed 2>/dev/null)"
if grep -qx aarch64-pc-windows-gnullvm <<<"$installed_targets"; then
  ok "rust target" "aarch64-pc-windows-gnullvm (pinned toolchain)"
else
  bad "rust target" "aarch64-pc-windows-gnullvm not installed" "(cd guest/agent && rustup target add aarch64-pc-windows-gnullvm)" 0
fi
if (( LLVM_MINGW_OK )); then
  ok "llvm-mingw" "$LLVM_MINGW_TAG in $LLVM_MINGW_DIR"
else
  bad "llvm-mingw" "$LLVM_MINGW_TAG not in $LLVM_MINGW_DIR" "scripts/bootstrap.sh --fetch-llvm-mingw  (downloads $LLVM_MINGW_ASSET, ~125 MB, from GitHub; owner's approval)" 0
fi
# Optional developer path: the MSVC target with cargo-xwin. Never fatal,
# not even with --strict.
if grep -qx aarch64-pc-windows-msvc <<<"$installed_targets" &&
   { [[ -n "$RUSTUP_BIN" && -x "$RUSTUP_BIN/cargo-xwin" ]] || [[ -x "${CARGO_HOME:-$HOME/.cargo}/bin/cargo-xwin" ]] || have cargo-xwin; }; then
  ok "cargo-xwin (optional)" "found, with aarch64-pc-windows-msvc (guest/tools/build-agent.sh --msvc)"
else
  printf '  --    %-22s %s\n' "cargo-xwin (optional)" "not set up; only for build-agent.sh --msvc (downloads Microsoft's CRT/SDK, local use only)"
fi

# ---------------------------------------------------------------- summary
printf '\n'
if (( fatal > 0 )); then
  printf '\033[31m%d required tool(s) missing.\033[0m %d warning(s).\n' "$fatal" "$warn"
  exit 1
fi
printf '\033[32mReady for current work.\033[0m %d warning(s) for later milestones.\n' "$warn"
