#!/usr/bin/env bash
# collect_assets.sh <downloaded artifact dir> <out dir> <label>
#
# Turns build-release.yml's artifact into the flat list of release assets
# (docs/ci-plan.md "Release contents"): Seemless-<label>.dmg and .zip, every
# file of the source offer, and SHA256SUMS.txt over all of them. audit.txt,
# sign.txt and build-info.txt stay in the workflow artifact.
set -euo pipefail
dl="${1:?usage: collect_assets.sh <dl> <out> <label>}"
out="${2:?}"
label="${3:?}"

mkdir -p "$out"
for f in "Seemless-$label.dmg" "Seemless-$label.zip"; do
  [[ -f "$dl/$f" ]] || { echo "::error::$f is not in the build artifact"; exit 1; }
  cp "$dl/$f" "$out/"
done
src="$dl/Seemless-$label-sources"
[[ -f "$src/SOURCES.txt" ]] || { echo "::error::the source offer (Seemless-$label-sources/SOURCES.txt) is not in the build artifact"; exit 1; }
for f in "$src"/*; do
  name="$(basename "$f")"
  [[ -e "$out/$name" ]] && { echo "::error::two assets named $name"; exit 1; }
  cp "$f" "$out/"
done
( cd "$out" && sha256sum -- * > SHA256SUMS.txt )
cat "$out/SHA256SUMS.txt"
du -ch "$out"/* | tail -n 1
