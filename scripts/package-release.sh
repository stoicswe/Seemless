#!/usr/bin/env bash
# Builds a self-contained, signed Seemless.app plus a dmg and zip (WP8.1,
# WP8.2, WP8.5). Runbook and the owner's one-time setup: docs/release.md.
#
#   scripts/package-release.sh                  ad-hoc signed, local testing
#   scripts/package-release.sh --sign-identity "Seemless Self-Signed"
#                                               self-signed (Preview 1), not notarized
#   scripts/package-release.sh --sign-identity "Developer ID Application: Name (TEAMID)" \
#     --notary-profile seemless-notary          Developer ID + notarization (later)
#
# Options:
#   --sign-identity <id>   certificate name or SHA-1 (or SEEMLESS_SIGN_IDENTITY)
#   --keychain <path>      sign from another keychain, tests only
#                          (or SEEMLESS_SIGN_KEYCHAIN)
#   --notary-profile <p>   notarytool keychain profile (or SEEMLESS_NOTARY_PROFILE)
#   Flags win over the variables; CI keeps using the variables.
#   --skip-notarize        sign with the identity but do not submit
#   --allow-newer-minos    let the audit pass when bundled libraries need a
#                          newer macOS than LSMinimumSystemVersion (local
#                          testing only; the output is marked NOT RELEASABLE)
#   --bundle-version <v>   CFBundleVersion (default Seemless.version; CI's
#                          UTC build time YYYYMMDD.HHMM, docs/ci-plan.md)
#   --label <name>         dmg/zip name Seemless-<name> (default Seemless.version;
#                          CI: e.g. 0.0.1-nightly.20261221.abc1234)
#   --no-metal-shader-converter
#                          leave Apple's converter out (DXIL on airconv, SM 6.1):
#                          CI nightlies/betas without the installer only; never
#                          for a release (docs/ci-plan.md)
#
# Steps: build the app (release), seemlessctl and the guest tools, copy the bundle to
# build/release/, bundle the host stack from build/prefix
# (scripts/release/bundle_stack.py), copy image/ assets, write the
# third-party notices (gen_notices.py), audit with otool (audit-bundle.sh,
# fails the build), sign inside-out (sign-app.sh), make the dmg, notarize and
# staple when a notary profile is set, then the zip and SHA256SUMS.
#
# Guest tools (owner, 2026-12-15): the agent (LLVM-MinGW build, docs/10 Q12),
# seemless-tools-setup.exe and seemless-tools.iso without drivers go into
# Contents/Resources/guest-tools (guest/tools/build.sh, staged in
# build/release/guest-tools; needs the gnullvm target and LLVM-MinGW, see
# guest/tools/build-agent.sh). New VMs get the agent from there, and VMs
# without one get a tools CD the app builds with the downloaded drivers.
#
# Guest drivers: none are bundled. The app downloads UTM's signed Neptune
# driver on the user's Mac, pinned and SHA-256-checked (owner decision Q13,
# kit GuestDriverInstaller); the audit fails if a driver file gets in.
#
# Secrets: none are read or stored here. The identity is a certificate name
# in the login keychain; the notary profile is a name created once with
# `xcrun notarytool store-credentials` (credentials stay in the keychain).
# Publishing the outputs is the owner's job.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
rel="$repo/scripts/release"
prefix="$repo/build/prefix"
out="$repo/build/release"
notarize=1
audit_flags=()
app_flags=()
label=""
stack_flags=()
notice_flags=()

need() { [[ $2 -ge 2 ]] || { echo "$1 needs a value" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-notarize) notarize=0 ;;
    --allow-newer-minos) audit_flags+=(--allow-newer-minos) ;;
    --sign-identity) need "$1" $#; export SEEMLESS_SIGN_IDENTITY="$2"; shift ;;
    --sign-identity=*) export SEEMLESS_SIGN_IDENTITY="${1#*=}" ;;
    --keychain) need "$1" $#; export SEEMLESS_SIGN_KEYCHAIN="$2"; shift ;;
    --keychain=*) export SEEMLESS_SIGN_KEYCHAIN="${1#*=}" ;;
    --notary-profile) need "$1" $#; export SEEMLESS_NOTARY_PROFILE="$2"; shift ;;
    --notary-profile=*) export SEEMLESS_NOTARY_PROFILE="${1#*=}" ;;
    --bundle-version) need "$1" $#; app_flags+=(--bundle-version "$2"); shift ;;
    --bundle-version=*) app_flags+=(--bundle-version "${1#*=}") ;;
    --label) need "$1" $#; label="$2"; shift ;;
    --label=*) label="${1#*=}" ;;
    --no-metal-shader-converter) stack_flags+=(--no-metal-shader-converter)
                                 notice_flags+=(--omit "Apple Metal Shader Converter") ;;
    -h|--help) sed -n '2,44p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
identity="${SEEMLESS_SIGN_IDENTITY:-}"
profile="${SEEMLESS_NOTARY_PROFILE:-}"

[[ -x "$prefix/bin/qemu-system-aarch64" ]] || { echo "package: $prefix missing: run scripts/build-deps.sh all" >&2; exit 1; }
version="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' "$repo/kit/Sources/SeemlessKit/Seemless.swift")"
label="${label:-$version}"
[[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "--label may only hold letters, digits, '.', '_' and '-'" >&2; exit 2; }
step() { printf '\n== %s\n' "$*"; }

step "build app and seemlessctl (release)"
"$repo/scripts/build-app.sh" --release ${app_flags[@]+"${app_flags[@]}"} >/dev/null
swift build --package-path "$repo/kit" -c release --product seemlessctl >/dev/null
swift build --package-path "$repo/kit" -c release --product seemless-finewine-runner >/dev/null
ctl="$(swift build --package-path "$repo/kit" -c release --show-bin-path)/seemlessctl"
runner="$(swift build --package-path "$repo/kit" -c release --show-bin-path)/seemless-finewine-runner"

step "build the guest tools (agent, seemless-tools-setup.exe, tools ISO without drivers)"
tools_out="$out/guest-tools"
rm -rf "$tools_out"
"$repo/guest/tools/build.sh" --out "$tools_out" >/dev/null
for f in agent/seemless-agent-svc.exe agent/seemless-agent.exe agent/seemless-tools-setup.exe agent/version.txt install.cmd seemless-tools.iso; do
  [[ -f "$tools_out/$f" ]] || { echo "package: guest tools incomplete: $tools_out/$f missing" >&2; exit 1; }
done
echo "guest tools $(tr -d '\r' < "$tools_out/agent/version.txt")"
# Licences of what the exes link (THIRD_PARTY.md rows point here).
python3 -I "$rel/agent_licenses.py" "$tools_out/licenses"

step "assemble build/release/Seemless.app"
mkdir -p "$out"
app="$out/Seemless.app"
# Leave an existing source offer (Seemless-*-sources/) alone.
rm -rf "$app" "$out"/Seemless-*.dmg "$out"/Seemless-*.zip "$out"/SHA256SUMS "$out"/audit.txt "$out"/notarize.txt "$out"/sign.txt
ditto "$repo/build/app/Seemless.app" "$app"
codesign --remove-signature "$app" 2>/dev/null || true
python3 -I "$rel/bundle_stack.py" "$prefix" "$app" --seemlessctl "$ctl" --helper "$runner" ${stack_flags[@]+"${stack_flags[@]}"}
mkdir -p "$app/Contents/Resources/image"
rsync -a --exclude 'recipes/inventory' --exclude '.DS_Store' "$repo/image/" "$app/Contents/Resources/image/"
# Q13: no guest drivers in the app, even if a developer build carried some.
rm -rf "$app/Contents/Resources/guest-drivers"
# The guest tools (GuestTools.locate() looks here): agent/, install.cmd and
# the ISO, not build.sh's iso/ staging folder.
rm -rf "$app/Contents/Resources/guest-tools"
mkdir -p "$app/Contents/Resources/guest-tools"
cp -R "$tools_out/agent" "$tools_out/install.cmd" "$tools_out/seemless-tools.iso" "$app/Contents/Resources/guest-tools/"
python3 -I "$rel/gen_notices.py" "$repo" "$app" "$version" ${notice_flags[@]+"${notice_flags[@]}"}

step "audit"
"$rel/audit-bundle.sh" ${audit_flags[@]+"${audit_flags[@]}"} "$app" | tee "$out/audit.txt"
releasable=1
grep -q "NOT RELEASABLE" "$out/audit.txt" && releasable=0

step "sign"
SEEMLESS_SIGN_IDENTITY="${identity:--}" "$rel/sign-app.sh" "$app" | tee "$out/sign.txt"
kind="$(sed -n 's/^sign: kind=\([a-z-]*\).*/\1/p' "$out/sign.txt")"
dmg_flags=(--force)
[[ -n "${SEEMLESS_SIGN_KEYCHAIN:-}" ]] && dmg_flags+=(--keychain "$SEEMLESS_SIGN_KEYCHAIN")
[[ $kind == developer-id ]] && dmg_flags+=(--timestamp)

step "dmg"
dmg="$out/Seemless-$label.dmg"
stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Seemless.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "Seemless $version" -srcfolder "$stage" -fs APFS -format UDZO -ov "$dmg"
if [[ $kind != adhoc ]]; then codesign "${dmg_flags[@]}" --sign "$identity" "$dmg"; fi

case "$kind" in
  developer-id)
    if [[ -z "$profile" || $notarize == 0 ]]; then
      echo "package: Developer ID signed, not notarized (pass --notary-profile)"
    elif [[ $releasable == 0 ]]; then
      echo "package: not notarizing: the audit marked this build NOT RELEASABLE" >&2
    else
      step "notarize (notarytool, profile $profile)"
      # Notarizing the dmg also notarizes the app inside it (tickets are per
      # code hash), so both can be stapled from one submission.
      xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait | tee "$out/notarize.txt"
      grep -q "status: Accepted" "$out/notarize.txt" || { echo "package: notarization not accepted (xcrun notarytool log <id> --keychain-profile $profile)" >&2; exit 1; }
      xcrun stapler staple "$dmg"
      xcrun stapler staple "$app"
      spctl --assess --type execute -vv "$app"
    fi ;;
  apple-development)
    [[ -n "$profile" ]] && echo "package: notary profile ignored: Apple Development code cannot be notarized"
    echo "package: Apple Development signed, not notarized: for this developer's Macs, not for publishing" ;;
  self-signed)
    # Apple notarizes only Developer ID code. Preview 1 ships like this
    # (owner, 2026-11-24); testers allow the app once (docs/release.md).
    [[ -n "$profile" ]] && echo "package: notary profile ignored: a self-signed app cannot be notarized"
    echo "package: self-signed, not notarized: Gatekeeper asks testers to allow it once (docs/release.md)" ;;
  *)
    echo "package: ad-hoc signed: runs on this Mac only; not for publishing" ;;
esac

step "zip and checksums"
zip="$out/Seemless-$label.zip"
ditto -c -k --keepParent "$app" "$zip"
( cd "$out" && shasum -a 256 "$(basename "$dmg")" "$(basename "$zip")" > SHA256SUMS )
du -sh "$app" "$dmg" "$zip"
[[ $releasable == 1 ]] || echo "package: NOT RELEASABLE (see audit.txt)"
echo "package: done. Source offer: scripts/release/source-archive.sh"
