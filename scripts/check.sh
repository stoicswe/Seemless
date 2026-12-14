#!/usr/bin/env bash
# Run every check that works on a Mac without a VM. CI runs this too.
#
# Usage: scripts/check.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# rustup's cargo and rustc, wherever rustup lives, even when Homebrew's
# cargo comes first on PATH (scripts/lib/rust-env.sh).
source "$ROOT/scripts/lib/rust-env.sh"

step() { printf '\n== %s\n' "$1"; }

step "bootstrap"
"$ROOT/scripts/bootstrap.sh"

# docs/01 D17: no environment switches. The app reads no environment at all
# (settings, typed launch arguments); the kit and seemlessctl read no
# SEEMLESS_* variable (typed options). Children may still get variables the
# app sets for them.
step "no environment switches (D17)"
env_reads="$(grep -rnE 'processInfo\.environment|getenv\(' "$ROOT/app/Seemless" --include='*.swift' || true)
$(grep -rnE '(\[|getenv\()[[:space:]]*"SEEMLESS_' "$ROOT/kit/Sources" --include='*.swift' || true)"
if [[ -n "${env_reads//[[:space:]]/}" ]]; then
  printf '%s\n' "$env_reads" | sed '/^$/d' >&2
  echo "environment reads found: use a setting or a typed option instead (docs/01 D17)" >&2
  exit 1
fi

step "generated protocol types up to date (proto/ -> kit)"
CARGO="$CARGO" "$ROOT/scripts/gen-proto.sh" --check

step "swift build + test (kit)"
swift build --package-path "$ROOT/kit"
swift test --package-path "$ROOT/kit"

step "app bundle (SwiftUI, app/)"
"$ROOT/scripts/build-app.sh" >/dev/null

step "release scripts (syntax, THIRD_PARTY.md shipped table)"
for f in "$ROOT"/scripts/package-release.sh "$ROOT"/scripts/release/*.sh; do bash -n "$f"; done
for f in "$ROOT"/scripts/release/*.py; do python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$f"; done
python3 -I "$ROOT/scripts/release/gen_notices.py" --check "$ROOT"
plutil -lint -s "$ROOT"/app/Entitlements/*.entitlements

# Cargo and rustup run inside guest/agent: rustup picks the toolchain from
# the current directory's rust-toolchain.toml (pinned 1.99.1, with the
# Windows target), not from --manifest-path.
step "cargo check + test (guest/agent, host target)"
(cd "$ROOT/guest/agent" && "$CARGO" check --workspace && "$CARGO" test --workspace)

# The published agent's target is aarch64-pc-windows-gnullvm (LLVM-MinGW,
# docs/10 Q12). `cargo check` does not link, so CI needs only the rustup
# target, not the LLVM-MinGW toolchain.
win_targets="$(cd "$ROOT/guest/agent" && rustup target list --installed 2>/dev/null)"
if grep -qx aarch64-pc-windows-gnullvm <<<"$win_targets"; then
  step "cargo check (guest/agent, aarch64-pc-windows-gnullvm)"
  (cd "$ROOT/guest/agent" && "$CARGO" check --workspace --target aarch64-pc-windows-gnullvm)
elif grep -qx aarch64-pc-windows-msvc <<<"$win_targets"; then
  step "cargo check (guest/agent, aarch64-pc-windows-msvc; add aarch64-pc-windows-gnullvm, the published target)"
  (cd "$ROOT/guest/agent" && "$CARGO" check --workspace --target aarch64-pc-windows-msvc)
else
  step "cargo check (Windows target) skipped: (cd guest/agent && rustup target add aarch64-pc-windows-gnullvm)"
fi

printf '\nAll checks passed.\n'
