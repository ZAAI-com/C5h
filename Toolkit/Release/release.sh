#!/bin/bash
# C5h release script: archives, signs, notarizes, and packages a DMG.
#
# Required environment:
#   DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"
#
# Required for notarization (the build fails without them, unless
# ALLOW_UNNOTARIZED=1 is set for a local/dev DMG):
#   APPLE_ID="apple-id@example.com"
#   APPLE_TEAM_ID="ABCDEFGHIJ"
#   APPLE_APP_PASSWORD="app-specific password"  # for notarytool
#
# Usage: ./Toolkit/Release/release.sh <version> <build-number>
# Example: ./Toolkit/Release/release.sh 2.0.0 5
set -euo pipefail
cd "$(dirname "$0")/../.."

usage() {
  echo "usage: release.sh <version> <build-number>" >&2
}

if [ "$#" -ne 2 ]; then
  usage
  exit 2
fi

VERSION="$1"
BUILD_NUMBER="$2"

if ! [[ "${VERSION}" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "ERROR: version must be strict semver without leading zeros (for example, 2.0.0). Got: ${VERSION}" >&2
  exit 2
fi
if ! [[ "${BUILD_NUMBER}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: build number must be a positive integer (for example, 5). Got: ${BUILD_NUMBER}" >&2
  exit 2
fi

SCHEME="C5h"
WORKSPACE="C5h.xcworkspace"
ARCHIVE="build/C5h-${VERSION}.xcarchive"
EXPORT_DIR="build/export-${VERSION}"
DMG="build/C5h-${VERSION}.dmg"

if [ -z "${DEVELOPER_ID_APPLICATION:-}" ]; then
  echo "ERROR: DEVELOPER_ID_APPLICATION is required for a signed build." >&2
  exit 2
fi

# Notarization is mandatory for distributable builds. If any credential is
# missing the build fails fast, so we never silently ship an unnotarized DMG.
# Set ALLOW_UNNOTARIZED=1 to opt out for local/dev DMGs only.
NOTARIZE=1
if [ -z "${APPLE_ID:-}" ] || [ -z "${APPLE_TEAM_ID:-}" ] || [ -z "${APPLE_APP_PASSWORD:-}" ]; then
  if [ "${ALLOW_UNNOTARIZED:-0}" = "1" ]; then
    echo "WARNING: APPLE_ID/APPLE_TEAM_ID/APPLE_APP_PASSWORD missing; building an UNNOTARIZED DMG (ALLOW_UNNOTARIZED=1). Do not distribute this build." >&2
    NOTARIZE=0
  else
    echo "ERROR: notarization requires APPLE_ID, APPLE_TEAM_ID, and APPLE_APP_PASSWORD." >&2
    echo "       Set ALLOW_UNNOTARIZED=1 to build an unnotarized dev DMG instead." >&2
    exit 2
  fi
fi

mkdir -p build

echo "==> Build universal helper executable"
# The main app archives universal (arm64 + x86_64), so the embedded helper must
# match. One multi-arch build makes a universal binary. Ask SwiftPM where it
# wrote it: the layout differs between toolchains (Swift 6.4 writes every
# architecture to .build/out/Products, so per-arch builds overwrite each other
# and the old per-triple paths go stale).
HELPER_BUILD=(swift build --package-path Packages/C5hHelper -c release --arch arm64 --arch x86_64)
"${HELPER_BUILD[@]}"
HELPER_BIN="$("${HELPER_BUILD[@]}" --show-bin-path)/C5hHelper"
cp "${HELPER_BIN}" build/C5hHelper-universal
for slice in arm64 x86_64; do
  if ! lipo -archs build/C5hHelper-universal | tr ' ' '\n' | grep -qx "${slice}"; then
    echo "ERROR: helper binary at ${HELPER_BIN} lacks the ${slice} slice." >&2
    exit 1
  fi
done
lipo -info build/C5hHelper-universal

# SPM dependency bundle targets (e.g. GRDB's GRDB_GRDB resource bundle) do not
# inherit the app target's DEVELOPMENT_TEAM and fail archive signing without it,
# so the team is passed on the command line. Prefer APPLE_TEAM_ID; otherwise fall
# back to the 10-character team embedded in the Developer ID identity ("(TEAMID)").
TEAM_ID="${APPLE_TEAM_ID:-}"
if [ -z "$TEAM_ID" ]; then
  TEAM_ID="$(printf '%s' "$DEVELOPER_ID_APPLICATION" | sed -n 's/.*(\([A-Z0-9]\{10\}\))$/\1/p')"
fi
if [ -z "$TEAM_ID" ]; then
  echo "ERROR: could not determine the signing team; set APPLE_TEAM_ID or include it in DEVELOPER_ID_APPLICATION." >&2
  exit 2
fi

echo "==> Archive main app"
# Sparkle compares the globally increasing CFBundleVersion to decide whether an
# update is newer. Keep it independent from the user-visible marketing version.
xcodebuild \
  -workspace "${WORKSPACE}" \
  -scheme "${SCHEME}" \
  -configuration Release \
  -destination 'platform=macOS' \
  -archivePath "${ARCHIVE}" \
  archive \
  CODE_SIGN_IDENTITY="${DEVELOPER_ID_APPLICATION}" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="${TEAM_ID}" \
  ENABLE_HARDENED_RUNTIME=YES \
  MARKETING_VERSION="${VERSION}" \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER}"

echo "==> Embed helper binary"
HELPER_DST="${ARCHIVE}/Products/Applications/${SCHEME}.app/Contents/Helpers"
mkdir -p "${HELPER_DST}"
cp build/C5hHelper-universal "${HELPER_DST}/C5hHelper"
codesign --force --options runtime --timestamp --sign "${DEVELOPER_ID_APPLICATION}" \
  "${HELPER_DST}/C5hHelper"

echo "==> Embed LaunchAgent plist"
LA_DST="${ARCHIVE}/Products/Applications/${SCHEME}.app/Contents/Library/LaunchAgents"
mkdir -p "${LA_DST}"
cp Resources/com.zaai.c5h.helper.plist "${LA_DST}/"

echo "==> Re-sign main app bundle (helper changed)"
# Outer bundle only: codesign --deep is forbidden here because it would
# re-sign Sparkle's nested Autoupdate and Updater.app and break their
# signatures (the archive already signed them correctly, and the helper was
# signed individually above). Deep VERIFICATION below is fine.
codesign --force --options runtime --timestamp \
  --preserve-metadata=entitlements \
  --sign "${DEVELOPER_ID_APPLICATION}" \
  "${ARCHIVE}/Products/Applications/${SCHEME}.app"

echo "==> Verify universal slices"
# Run on every build (notarized or not) so an architecture or signing regression
# fails fast instead of shipping an inconsistent bundle.
APP="${ARCHIVE}/Products/Applications/${SCHEME}.app"
# Xcode 27.3's lipo can treat a second architecture as another input file.
for slice in arm64 x86_64; do
  lipo "${APP}/Contents/MacOS/${SCHEME}" -verify_arch "${slice}"
  lipo "${APP}/Contents/Helpers/C5hHelper" -verify_arch "${slice}"
done
codesign --verify --deep --strict --verbose=2 "${APP}"

echo "==> Verify Sparkle framework and update metadata"
# A bundle missing Sparkle's update helpers or the SU* Info.plist keys would
# ship with in-app updates silently broken, so fail fast here.
SPARKLE_FW="${APP}/Contents/Frameworks/Sparkle.framework"
for required in \
  "${SPARKLE_FW}" \
  "${SPARKLE_FW}/Versions/B/Autoupdate" \
  "${SPARKLE_FW}/Versions/B/Updater.app"; do
  if [ ! -e "${required}" ]; then
    echo "ERROR: expected ${required} in the app bundle, not found." >&2
    exit 3
  fi
done
codesign --verify --strict --verbose=2 "${SPARKLE_FW}"

INFO_PLIST="${APP}/Contents/Info.plist"
SHORT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${INFO_PLIST}")"
if [ "${SHORT_VERSION}" != "${VERSION}" ]; then
  echo "ERROR: CFBundleShortVersionString is '${SHORT_VERSION}', expected '${VERSION}'." >&2
  exit 3
fi
if [ "${BUNDLE_VERSION}" != "${BUILD_NUMBER}" ]; then
  echo "ERROR: CFBundleVersion is '${BUNDLE_VERSION}', expected build '${BUILD_NUMBER}'; Sparkle would misorder this release." >&2
  exit 3
fi
for key in \
  SUPublicEDKey \
  SUFeedURL \
  SURequireSignedFeed \
  SUVerifyUpdateBeforeExtraction \
  SUSignedFeedFailureExpirationInterval; do
  if ! /usr/libexec/PlistBuddy -c "Print :${key}" "${INFO_PLIST}" >/dev/null 2>&1; then
    echo "ERROR: ${key} missing from the app's Info.plist; Sparkle updates would not work." >&2
    exit 3
  fi
done
# Presence alone is not enough: shipping the checked-in placeholder would pass
# the loop above but break signature validation on every client.
ED_PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${INFO_PLIST}")"
if [ "${ED_PUBLIC_KEY}" = "REPLACE_WITH_GENERATE_KEYS_PUBLIC_KEY" ]; then
  echo "ERROR: SUPublicEDKey is still the placeholder; run generate_keys and put the real public key in C5h/Info.plist (see the Sparkle Auto-Updates runbook in .claude/CLAUDE.md)." >&2
  exit 3
fi
REQUIRE_SIGNED_FEED="$(/usr/libexec/PlistBuddy -c 'Print :SURequireSignedFeed' "${INFO_PLIST}")"
VERIFY_BEFORE_EXTRACTION="$(/usr/libexec/PlistBuddy -c 'Print :SUVerifyUpdateBeforeExtraction' "${INFO_PLIST}")"
SIGNED_FEED_FAILURE_EXPIRATION="$(/usr/libexec/PlistBuddy -c 'Print :SUSignedFeedFailureExpirationInterval' "${INFO_PLIST}")"
if [ "${REQUIRE_SIGNED_FEED}" != "true" ]; then
  echo "ERROR: SURequireSignedFeed must be true so appcast metadata is authenticated." >&2
  exit 3
fi
if [ "${VERIFY_BEFORE_EXTRACTION}" != "true" ]; then
  echo "ERROR: SUVerifyUpdateBeforeExtraction must be true when signed feeds are required." >&2
  exit 3
fi
if [ "${SIGNED_FEED_FAILURE_EXPIRATION}" != "0" ]; then
  echo "ERROR: SUSignedFeedFailureExpirationInterval must be 0 so unsigned feeds are never accepted." >&2
  exit 3
fi

echo "==> Export"
cat > build/export-options.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
</dict>
</plist>
EOF
xcodebuild \
  -exportArchive \
  -archivePath "${ARCHIVE}" \
  -exportPath "${EXPORT_DIR}" \
  -exportOptionsPlist build/export-options.plist

if [ "${NOTARIZE}" = "1" ]; then
  echo "==> Notarize app"
  ditto -c -k --keepParent "${EXPORT_DIR}/${SCHEME}.app" build/notarize.zip
  xcrun notarytool submit build/notarize.zip \
    --apple-id "${APPLE_ID}" \
    --team-id "${APPLE_TEAM_ID}" \
    --password "${APPLE_APP_PASSWORD}" \
    --wait
  xcrun stapler staple "${EXPORT_DIR}/${SCHEME}.app"
fi

echo "==> Build DMG"
# Stage only the .app so the disk image root does not also ship the exporter's
# DistributionSummary.plist / ExportOptions.plist / Packaging.log side files.
DMG_STAGE="build/dmg-${VERSION}"
rm -rf "${DMG_STAGE}"
mkdir -p "${DMG_STAGE}"
cp -R "${EXPORT_DIR}/${SCHEME}.app" "${DMG_STAGE}/"
hdiutil create -volname "C5h" -srcfolder "${DMG_STAGE}" -ov -format UDZO "${DMG}"

if [ "${NOTARIZE}" = "1" ]; then
  echo "==> Notarize DMG"
  # The DMG needs its own notarization ticket before it can be stapled; the app
  # ticket stapled above does not cover the disk image itself.
  xcrun notarytool submit "${DMG}" \
    --apple-id "${APPLE_ID}" \
    --team-id "${APPLE_TEAM_ID}" \
    --password "${APPLE_APP_PASSWORD}" \
    --wait

  echo "==> Staple DMG"
  # Stapling the DMG lets Gatekeeper validate the downloaded disk image offline
  # (e.g. a Homebrew cask install).
  xcrun stapler staple "${DMG}"

  echo "==> Verify notarization"
  # Fail the build if the notarization ticket did not actually take, instead of
  # silently shipping a DMG that triggers Gatekeeper warnings on install.
  xcrun stapler validate "${EXPORT_DIR}/${SCHEME}.app"
  xcrun stapler validate "${DMG}"
  codesign --verify --deep --strict --verbose=2 "${EXPORT_DIR}/${SCHEME}.app"
  # Gatekeeper's own verdict on the exported app; catches signing or stapling
  # problems that codesign and stapler alone can miss.
  spctl --assess --type execute --verbose=2 "${EXPORT_DIR}/${SCHEME}.app"
fi

echo "==> Compute SHA256"
shasum -a 256 "${DMG}" | awk '{print $1}' > "${DMG}.sha256"

echo "Done: ${DMG} (sha256: $(cat "${DMG}.sha256"))"
