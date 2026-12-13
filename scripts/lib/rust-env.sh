# Find rustup's cargo. Source this file; do not run it.
#
# Seemless needs rustup's cargo and rustc: they honour
# guest/agent/rust-toolchain.toml (pinned toolchain plus the Windows target).
# Homebrew's `rust` formula puts a plain cargo/rustc on PATH that ignores both.
#
# rustup's proxies live in different places:
#   - rustup.rs installer: ${CARGO_HOME:-~/.cargo}/bin (this Mac)
#   - Homebrew's `rustup` formula (keg-only): $(brew --prefix rustup)/bin.
#     GitHub's macOS runner images install it this way, with no ~/.cargo/bin.
#
# After sourcing:
#   RUSTUP_BIN    the directory holding rustup and its proxies, or empty
#   RUSTUP_CARGO  rustup's cargo proxy, or empty
#   CARGO         $CARGO if already set, else RUSTUP_CARGO, else any cargo on
#                 PATH (which may ignore rust-toolchain.toml)
#   PATH          RUSTUP_BIN first, so the `rustc` cargo runs is rustup's too

seemless_find_rustup_bin() {
  local dir candidates=()
  candidates+=("${CARGO_HOME:-$HOME/.cargo}/bin")
  if command -v rustup >/dev/null 2>&1; then
    candidates+=("$(dirname "$(command -v rustup)")")
  fi
  if command -v brew >/dev/null 2>&1; then
    candidates+=("$(brew --prefix rustup 2>/dev/null)/bin")
  fi
  for dir in "${candidates[@]}"; do
    [[ -x "$dir/rustup" && -x "$dir/cargo" ]] || continue
    # The proxies are links to the rustup binary itself, so `-ef` tells a
    # proxy from another cargo that happens to sit in the same directory:
    #   - rustup.rs: links in the same directory;
    #   - Homebrew: bin/ holds wrapper scripts (env_script_all_files) that
    #     exec the links in ../libexec/bin.
    if [[ "$dir/cargo" -ef "$dir/rustup" ]] ||
       [[ -e "$dir/../libexec/bin/cargo" && "$dir/../libexec/bin/cargo" -ef "$dir/../libexec/bin/rustup" ]]; then
      printf '%s\n' "$dir"
      return 0
    fi
  done
  return 1
}

RUSTUP_BIN="$(seemless_find_rustup_bin || true)"
RUSTUP_CARGO="${RUSTUP_BIN:+$RUSTUP_BIN/cargo}"
if [[ -n "$RUSTUP_BIN" ]]; then
  export PATH="$RUSTUP_BIN:$PATH"
fi
CARGO="${CARGO:-${RUSTUP_CARGO:-$(command -v cargo || true)}}"
