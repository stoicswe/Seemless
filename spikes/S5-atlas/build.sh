#!/usr/bin/env bash
# Builds s5atlas.exe (Windows ARM64) with cargo-xwin, from the owner's
# existing ~/Library/Caches/cargo-xwin (never a fresh download).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
source "$ROOT/scripts/lib/rust-env.sh"
[[ -f "$HOME/Library/Caches/cargo-xwin/xwin/DONE" ]] || { echo "no cargo-xwin cache; the owner runs the first xwin build" >&2; exit 1; }
export XWIN_ARCH=aarch64
[[ -d /opt/homebrew/opt/llvm/bin ]] && export PATH="/opt/homebrew/opt/llvm/bin:$PATH"
cd "$HERE"
"$CARGO" xwin build --target aarch64-pc-windows-msvc --release
mkdir -p out
cp target/aarch64-pc-windows-msvc/release/s5atlas.exe target/aarch64-pc-windows-msvc/release/s5install.exe target/aarch64-pc-windows-msvc/release/s5windows.exe out/
cp out/s5windows.exe out/s5resize.exe
echo "built $HERE/out/s5atlas.exe"
