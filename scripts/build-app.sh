#!/usr/bin/env bash
# Builds Seemless.app from the SwiftPM package in app/ into build/app/.
#
#   scripts/build-app.sh            debug build
#   scripts/build-app.sh --release  release build
#   scripts/build-app.sh --open     build, then launch
#   scripts/build-app.sh --open -- --root /tmp/sl --open welcome
#                                   build, then launch with the app's own
#                                   launch arguments (AppLaunchArguments:
#                                   --root, --open, --firstrun-*, --display-*;
#                                   docs/testing/desktop-mode.md). The app
#                                   reads no environment variables (D17).
#
# This is the development bundle: it finds the host stack (build/prefix) and
# image assets (image/) by walking up from its own location, so run it from
# build/app/ inside the repository.
#
# Signing: a stable identity keeps Keychain "Always Allow" across rebuilds
# (the Windows account password, Credentials.swift). An ad-hoc signature is
# only the binary's hash, so every rebuild looks like a new app and macOS
# asks for the login password again. The identity is, in order:
#   --sign-identity <id>     (or SEEMLESS_SIGN_IDENTITY) a name or SHA-1 from
#                            `security find-identity -p codesigning`;
#                            "-" forces ad-hoc
#   "Seemless Self-Signed"   if scripts/release/make-signing-cert.sh made it
#   the first "Apple Development:" identity in the keychain
#   ad-hoc                   when there is none of these
# --keychain <path> (or SEEMLESS_SIGN_KEYCHAIN) signs from another keychain
# (tests). Flags win over the variables, which CI keeps using.
#
# --bundle-version <v> sets CFBundleVersion (default: Seemless.version, like
# CFBundleShortVersionString). CI passes the UTC build time, YYYYMMDD.HHMM,
# one counter for every channel (docs/ci-plan.md); the short version is
# always Seemless.version.
#
# A self-contained, signed release app (QEMU, libraries, firmware and image
# assets inside the bundle) is scripts/package-release.sh, which starts from
# this script's --release output (docs/release.md).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
config=debug
open_after=0
bundle_version=""
app_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) config=release ;;
    --open) open_after=1 ;;
    --sign-identity) [[ $# -ge 2 ]] || { echo "--sign-identity needs a value" >&2; exit 2; }
                     export SEEMLESS_SIGN_IDENTITY="$2"; shift ;;
    --sign-identity=*) export SEEMLESS_SIGN_IDENTITY="${1#*=}" ;;
    --keychain) [[ $# -ge 2 ]] || { echo "--keychain needs a value" >&2; exit 2; }
                export SEEMLESS_SIGN_KEYCHAIN="$2"; shift ;;
    --keychain=*) export SEEMLESS_SIGN_KEYCHAIN="${1#*=}" ;;
    --bundle-version) [[ $# -ge 2 ]] || { echo "--bundle-version needs a value" >&2; exit 2; }
                      bundle_version="$2"; shift ;;
    --bundle-version=*) bundle_version="${1#*=}" ;;
    --) shift; app_args=("$@"); break ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
if [[ ${#app_args[@]} -gt 0 && $open_after == 0 ]]; then
  echo "app arguments after -- need --open" >&2; exit 2
fi

if [[ -n "$bundle_version" && ! "$bundle_version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "--bundle-version must be 1-3 dot-separated integers, got '$bundle_version'" >&2; exit 2
fi

swift build --package-path "$repo/app" -c "$config"
bin="$(swift build --package-path "$repo/app" -c "$config" --show-bin-path)/Seemless"

version="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' "$repo/kit/Sources/SeemlessKit/Seemless.swift")"
bundle_version="${bundle_version:-$version}"
bundle="$repo/build/app/Seemless.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin" "$bundle/Contents/MacOS/Seemless"
# FineWine's runner (WP6.9): Contents/Helpers/seemless-finewine-runner.
kitconfig=debug; [[ $config == release ]] && kitconfig=release
swift build --package-path "$repo/kit" -c "$kitconfig" --product seemless-finewine-runner
mkdir -p "$bundle/Contents/Helpers"
cp "$(swift build --package-path "$repo/kit" -c "$kitconfig" --show-bin-path)/seemless-finewine-runner" "$bundle/Contents/Helpers/"

cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>app.seemless.Seemless</string>
  <key>CFBundleName</key><string>Seemless</string>
  <key>CFBundleDisplayName</key><string>Seemless</string>
  <key>CFBundleExecutable</key><string>Seemless</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  <key>CFBundleVersion</key><string>${bundle_version}</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key><false/>
  <!-- "Open in Seemless" (GuestLaunch): Open With for Windows installers,
       as an alternate handler so Seemless never becomes their default app. -->
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Windows Program</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>com.microsoft.windows-executable</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Windows Installer Package</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key><array><string>msi</string><string>MSI</string></array>
    </dict>
  </array>
  <!-- Finder right-click > Services / Quick Actions > Open in Seemless -->
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Open in Seemless</string></dict>
      <key>NSMessage</key><string>openInSeemless</string>
      <key>NSPortName</key><string>Seemless</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key>
      <array><string>com.microsoft.windows-executable</string><string>com.microsoft.windows-installer</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

identity="${SEEMLESS_SIGN_IDENTITY:-}"
if [[ -z $identity ]]; then
  ids="$(security find-identity -p codesigning 2>/dev/null || true)"
  identity="$(sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Seemless Self-Signed"$/\1/p' <<<"$ids" | head -1)"
  [[ -n $identity ]] || identity="$(sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*"$/\1/p' <<<"$ids" | head -1)"
  [[ -n $identity ]] || identity=-
fi
sign_flags=(--force --sign "$identity")
[[ -n "${SEEMLESS_SIGN_KEYCHAIN:-}" ]] && sign_flags+=(--keychain "$SEEMLESS_SIGN_KEYCHAIN")
if ! { codesign "${sign_flags[@]}" "$bundle/Contents/Helpers/seemless-finewine-runner" &&
        codesign "${sign_flags[@]}" "$bundle"; } 2>"$repo/build/app/codesign.err"; then
  echo "warning: signing with '$identity' failed ($(head -1 "$repo/build/app/codesign.err")); signing ad-hoc" >&2
  identity=-
  codesign --force --sign - "$bundle/Contents/Helpers/seemless-finewine-runner"
  codesign --force --sign - "$bundle"
fi
rm -f "$repo/build/app/codesign.err"
if [[ $identity == - ]]; then
  echo "signed: ad-hoc (Keychain asks again after every rebuild)" >&2
else
  echo "signed: $(codesign -dvv "$bundle" 2>&1 | sed -n 's/^Authority=//p' | head -1)" >&2
fi
# Register with Launch Services so Finder offers Open With / the service.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$bundle" || true
/System/Library/CoreServices/pbs -update || true
echo "$bundle"
if [[ $open_after == 1 ]]; then
  if [[ ${#app_args[@]} -gt 0 ]]; then open -n "$bundle" --args "${app_args[@]}"; else open "$bundle"; fi
fi
