#!/usr/bin/env bash
# Builds build/Strata Files.app.
#
# Signs with $STRATA_SIGNING_IDENTITY, else the first "Developer ID Application" identity in your keychain, else ad-hoc.
# A stable signature matters: macOS ties privacy grants (Desktop, Documents, Full Disk Access) to it, so ad-hoc builds
# ask again after every rebuild.
#
#   scripts/build.sh            # release
#   scripts/build.sh debug
#   scripts/build.sh release --open
#
# Release builds (.github/workflows/release.yml) also set:
#   STRATA_VERSION, STRATA_BUILD_NUMBER   stamped into Info.plist (version like 1.2.3, build number digits)
#   STRATA_KEYCHAIN                       the keychain holding the signing identity
#   STRATA_TIMESTAMP=1                    a secure timestamp on the signature, which notarization requires
set -euo pipefail
cd "$(dirname "$0")/.."

config="${1:-release}"
# Checked before anything is built or removed.
if [[ -n "${STRATA_VERSION:-}" && ! "$STRATA_VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
  echo "STRATA_VERSION must look like 1.2.3" >&2; exit 1
fi
if [[ -n "${STRATA_BUILD_NUMBER:-}" && ! "$STRATA_BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "STRATA_BUILD_NUMBER must be digits" >&2; exit 1
fi
swift_build=(scripts/swift-macos.sh build -c "$config" --arch arm64)
products=(Strata StrataCLI StrataArchiveService StrataTableWorker StrataMediaWorker StrataPDFWorker StrataArchiveWorker StrataResourceCheck)
for product in "${products[@]}"; do
  "${swift_build[@]}" --product "$product"
done
bins="$("${swift_build[@]}" --show-bin-path)"
expected_sdk=$(xcrun --sdk macosx --show-sdk-version)
minimum=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
for product in "${products[@]}"; do
  versions=$(xcrun vtool -arch arm64 -show-build "$bins/$product")
  linked_sdk=$(awk '$1 == "sdk" { print $2 }' <<<"$versions")
  deployment=$(awk '$1 == "minos" { print $2 }' <<<"$versions")
  if [[ "$linked_sdk" != "$expected_sdk" || "$deployment" != "$minimum" ]]; then
    echo "$product records SDK $linked_sdk and minimum macOS $deployment. Expected SDK $expected_sdk and macOS $minimum." >&2
    exit 1
  fi
  # The SDK takes these two operators from Foundation on macOS 27.2, where betas of 27.2 lack them: calling one crashes.
  imports=$(xcrun nm -arch arm64 -u "$bins/$product")
  if [[ "$imports" == *'$s10Foundation4DateV2geoi'* || "$imports" == *'$s10Foundation4DateV2leoi'* ]]; then
    echo "$product compares dates with >= or <=, which crashes on betas of macOS 27.2. Use < or > instead." >&2
    exit 1
  fi
done
echo "Verified macOS SDK $expected_sdk and deployment target $minimum for all executables."

app="build/Strata Files.app"
command_line_tool="$app/Contents/Helpers/stratafiles"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
cp "$bins/Strata" "$app/Contents/MacOS/Strata Files"
# The encrypted index uses SQLCipher in both the build tree and the signed application.
mkdir -p "$app/Contents/Frameworks"
ditto "$bins/SQLCipher.framework" "$app/Contents/Frameworks/SQLCipher.framework"

# Sparkle (updates) travels in Frameworks; the binary looks for it there.
sparkle=$(find .build/artifacts -path "*Sparkle.xcframework/macos-*/Sparkle.framework" -maxdepth 6 -type d 2>/dev/null | head -1)
if [[ -n "$sparkle" ]]; then
  ditto "$sparkle" "$app/Contents/Frameworks/Sparkle.framework"
  # The XPC services are for sandboxed apps; Strata isn't one.
  rm -rf "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$app/Contents/Frameworks/Sparkle.framework/XPCServices"
fi
cp "$bins/StrataCLI" "$command_line_tool"
# SwiftPM resources are shipped with the app, so theme discovery also works away from the checkout.
cp -R "$bins/Strata_StrataTheme.bundle" "$app/Contents/Resources/Strata_StrataTheme.bundle"
cp -R "$bins/Strata_StrataPreviews.bundle" "$app/Contents/Resources/Strata_StrataPreviews.bundle"
python3 scripts/check-app-resources.py "$app" "$bins/StrataResourceCheck" Tests/PreviewDocuments/07-Issue36-Mermaid.md
# Credits for the third-party software Strata includes or builds on (Sparkle, libarchive) travel with the app.
cp -R Resources/FileComparison "$app/Contents/Resources/FileComparison"
cp THIRD_PARTY_NOTICES.md "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/Strata.sdef "$app/Contents/Resources/Strata.sdef"
if [[ -n "${STRATA_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $STRATA_VERSION" "$app/Contents/Info.plist"
fi
if [[ -n "${STRATA_BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $STRATA_BUILD_NUMBER" "$app/Contents/Info.plist"
fi
python3 scripts/build-icon.py "$app/Contents/Resources" "$app/Contents/Info.plist"

# Translations: every Localization/<code>.json becomes <code>.lproj (untranslated strings fall back to English), and
# the bundle lists the languages it has. Adding a language file is all it takes.
if [[ -f Localization/en.json ]]; then
  codes=$(python3 scripts/localize.py build "$app/Contents/Resources")
  plist="$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Delete :CFBundleLocalizations" "$plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations array" "$plist"
  for code in ${codes//,/ }; do
    /usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations: string $code" "$plist"
  done
  /usr/libexec/PlistBuddy -c "Delete :CFBundleDevelopmentRegion" "$plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :CFBundleDevelopmentRegion string en" "$plist"
fi

identity="${STRATA_SIGNING_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
fi
identity="${identity:--}"
sign=(--force --sign "$identity")
signer="ad-hoc"
if [[ "$identity" != "-" ]]; then
  # Hardened library validation needs a Team ID shared by Strata and its frameworks.
  sign+=(--options runtime)
  if [[ -n "${STRATA_KEYCHAIN:-}" ]]; then sign+=(--keychain "$STRATA_KEYCHAIN"); fi
  if [[ "${STRATA_TIMESTAMP:-}" == 1 ]]; then sign+=(--timestamp); fi
  signer="$identity"
fi
# Inside out: Sparkle's helpers, then the framework, the command-line helper, the archive service, and the bundle that
# seals them all.
codesign "${sign[@]}" "$app/Contents/Frameworks/SQLCipher.framework" >/dev/null
framework="$app/Contents/Frameworks/Sparkle.framework"
if [[ -d "$framework" ]]; then
  codesign "${sign[@]}" "$framework/Versions/B/Autoupdate" >/dev/null
  codesign "${sign[@]}" "$framework/Versions/B/Updater.app" >/dev/null
  codesign "${sign[@]}" "$framework" >/dev/null
fi
codesign "${sign[@]}" "$command_line_tool" >/dev/null
# Archives are read in an XPC service with an App Sandbox of its own, by a worker per read that inherits it: neither can
# reach your files, the network or devices, and both refuse to read without their entitlements. macOS ties a sandbox
# container to the signature that made it, and a build signed another way can take it over: only distribution builds
# (STRATA_VERSION) use the shipped service identifier, so a local build never touches an installed Strata's container.
local_identifier=""
if [[ -z "${STRATA_VERSION:-}" ]]; then local_identifier=dev.strata.app.local.ArchiveService; fi
scripts/archive-service.sh "$app" "$bins" --identifier "$local_identifier" \
  --service-entitlements Sources/StrataArchiveService/ArchiveService.entitlements \
  --worker-entitlements Sources/StrataArchiveWorker/ArchiveWorker.entitlements -- "${sign[@]}"
codesign "${sign[@]}" "$app" >/dev/null
echo "Built $app ($config, signed $signer)"

if [[ "${2:-}" == "--open" ]]; then
  # Older builds have a different process name, shared by unrelated apps. Respect a refused Quit.
  xcrun swift - <<'SWIFT'
import AppKit
let copies = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.strata.app")
for copy in copies { copy.terminate() }
let deadline = ProcessInfo.processInfo.systemUptime + 5
while copies.contains(where: { !$0.isTerminated }) {
    guard ProcessInfo.processInfo.systemUptime < deadline else {
        fputs("Quit Strata Files before opening this build.\n", stderr)
        exit(1)
    }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
}
SWIFT
  open "$app"
fi
