#!/bin/bash
#
# Builds a signed universal Mac MTP.app and packages it in a drag-to-Applications
# DMG alongside the corresponding LGPL library source archive and checksum.
#
# Usage:
#
#   ./Scripts/build-release-dmg.sh [options] [output.dmg]
#
# Options:
#   --notary-profile <name>   Submit and staple the app and DMG with notarytool
#                             (can also be set via MACMTP_NOTARY_PROFILE)
#   --development             Build with Apple Development signing instead of
#                             Developer ID export (for local testing only)
#   -h, --help                Show this help
#
# Verifies Vendor/ and writes the corresponding library source archive and
# checksum beside the DMG. Distribute all three files together.
#
set -euo pipefail
export COPYFILE_DISABLE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"
DERIVED_DATA="$ROOT/.build/release-dmg"
DIST="$ROOT/.build/dist"
DMG=""
SIGNING_MODE="developer-id"
NOTARY_PROFILE="${MACMTP_NOTARY_PROFILE:-}"

usage() {
    sed -n '3,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --notary-profile)
            [[ $# -ge 2 ]] || fail "--notary-profile requires a keychain profile name"
            NOTARY_PROFILE="$2"
            shift 2
            ;;
        --development)
            SIGNING_MODE="development"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            fail "unknown option: $1"
            ;;
        *)
            [[ -z "$DMG" ]] || fail "unexpected extra argument: $1"
            DMG="$1"
            shift
            ;;
    esac
done

DMG="${DMG:-$DIST/MacMTP.dmg}"
if [[ "$DMG" != /* ]]; then
    DMG="$PWD/$DMG"
fi
if [[ "$SIGNING_MODE" == "development" && -n "$NOTARY_PROFILE" ]]; then
    fail "--notary-profile cannot be combined with --development"
fi

RELEASE_DIR="$(dirname "$DMG")"
SOURCE_ARCHIVE="$RELEASE_DIR/libmtp-$LIBMTP_VERSION-macmtp-src.tar.gz"

for tool in xcodebuild xcrun codesign hdiutil ditto; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool is missing: $tool"
done

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/macmtp-release-dmg.XXXXXX")"
ARCHIVE="$TEMP_ROOT/MacMTP.xcarchive"
EXPORT_DIR="$TEMP_ROOT/export"
EXPORT_PLIST="$TEMP_ROOT/ExportOptions.plist"
STAGE="$TEMP_ROOT/stage"
APP_ZIP="$TEMP_ROOT/MacMTP.zip"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

unregister_app() {
    local app_path="$1"
    if [[ -d "$app_path/Contents/Extensions/MacMTPFSKit.appex" ]]; then
        /usr/bin/pluginkit -r "$app_path/Contents/Extensions/MacMTPFSKit.appex" \
            >/dev/null 2>&1 || true
    fi
    if [[ -d "$app_path" ]]; then
        "$LSREGISTER" -u "$app_path" >/dev/null 2>&1 || true
    fi
}

# Retire every temporary/DerivedData build registration so only the installed
# /Applications copy remains registered as the active FSKit module.
cleanup() {
    unregister_app "$DERIVED_DATA/Build/Products/Release/Mac MTP.app"
    unregister_app "$DERIVED_DATA/Build/Intermediates.noindex/ArchiveIntermediates/MacMTP/InstallationBuildProductsLocation/Applications/Mac MTP.app"
    unregister_app "$ARCHIVE/Products/Applications/Mac MTP.app"
    unregister_app "$EXPORT_DIR/Mac MTP.app"
    unregister_app "$STAGE/Mac MTP.app"
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

log "Verifying vendored dependencies"
"$ROOT/Scripts/verify-native-deps.sh"

log "Packaging corresponding library source"
"$ROOT/Scripts/package-lgpl-source.sh" "$RELEASE_DIR"
"$ROOT/Scripts/verify-native-deps.sh" --release-dir "$RELEASE_DIR"

if [[ "$SIGNING_MODE" == "developer-id" ]]; then
    TEAM_ID="$(xcodebuild \
        -project "$ROOT/MacMTP.xcodeproj" \
        -scheme MacMTP \
        -configuration Release \
        -showBuildSettings 2>/dev/null | sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM = //p' | head -1)"
    [[ -n "$TEAM_ID" ]] || fail "DEVELOPMENT_TEAM is not configured for Release"

    log "Archiving universal Release app"
    xcodebuild \
        -project "$ROOT/MacMTP.xcodeproj" \
        -scheme MacMTP \
        -configuration Release \
        -destination 'generic/platform=macOS' \
        -derivedDataPath "$DERIVED_DATA" \
        -archivePath "$ARCHIVE" \
        -allowProvisioningUpdates \
        ARCHS='arm64 x86_64' \
        ONLY_ACTIVE_ARCH=NO \
        archive

    cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>destination</key>
    <string>export</string>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
</dict>
</plist>
EOF

    log "Exporting Developer ID signed app"
    xcodebuild \
        -exportArchive \
        -archivePath "$ARCHIVE" \
        -exportPath "$EXPORT_DIR" \
        -exportOptionsPlist "$EXPORT_PLIST" \
        -allowProvisioningUpdates

    APP="$EXPORT_DIR/Mac MTP.app"
else
    log "Building Apple Development signed universal Release app"
    xcodebuild \
        -project "$ROOT/MacMTP.xcodeproj" \
        -scheme MacMTP \
        -configuration Release \
        -destination 'generic/platform=macOS' \
        -derivedDataPath "$DERIVED_DATA" \
        -allowProvisioningUpdates \
        ARCHS='arm64 x86_64' \
        ONLY_ACTIVE_ARCH=NO \
        build

    APP="$DERIVED_DATA/Build/Products/Release/Mac MTP.app"
fi

[[ -d "$APP" ]] || fail "build did not produce $APP"

log "Staging DMG contents"
mkdir -p "$STAGE" "$(dirname "$DMG")"
ditto "$APP" "$STAGE/Mac MTP.app"
ln -s /Applications "$STAGE/Applications"
xattr -cr "$STAGE/Mac MTP.app"

log "Verifying code signatures"
codesign --verify --deep --strict --verbose=2 "$STAGE/Mac MTP.app"

SIGNING_IDENTITY=""
if [[ "$SIGNING_MODE" == "developer-id" ]]; then
    for target in \
        "$STAGE/Mac MTP.app" \
        "$STAGE/Mac MTP.app/Contents/Extensions/MacMTPFSKit.appex" \
        "$STAGE/Mac MTP.app/Contents/Frameworks/libmtp.9.dylib" \
        "$STAGE/Mac MTP.app/Contents/Frameworks/libusb-1.0.0.dylib"; do
        sig_info="$(codesign -dvv "$target" 2>&1)"
        grep -q '^Authority=Developer ID Application:' <<<"$sig_info" \
            || fail "$target is not signed with Developer ID Application"
        grep -q 'flags=0x[0-9a-fA-F]*(runtime)' <<<"$sig_info" \
            || fail "$target does not have hardened runtime enabled"
        grep -q '^Timestamp=' <<<"$sig_info" \
            || fail "$target does not have a secure timestamp"
    done
    SIGNING_IDENTITY="$(codesign -dvv "$STAGE/Mac MTP.app" 2>&1 \
        | sed -n 's/^Authority=\(Developer ID Application:.*\)$/\1/p' | head -1)"
fi

if [[ -n "$NOTARY_PROFILE" ]]; then
    log "Submitting Mac MTP.app for notarization"
    ditto -c -k --sequesterRsrc --keepParent "$STAGE/Mac MTP.app" "$APP_ZIP"
    xcrun notarytool submit "$APP_ZIP" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait

    log "Stapling notarization ticket to Mac MTP.app"
    xcrun stapler staple "$STAGE/Mac MTP.app"
    xcrun stapler validate "$STAGE/Mac MTP.app"
fi

log "Creating disk image"
rm -f "$DMG"
hdiutil create \
    -volname "Mac MTP" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG"

if [[ -n "$SIGNING_IDENTITY" ]]; then
    log "Signing disk image"
    codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$DMG"
    codesign --verify --verbose=2 "$DMG"
fi

if [[ -n "$NOTARY_PROFILE" ]]; then
    log "Submitting disk image for notarization"
    xcrun notarytool submit "$DMG" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait

    log "Stapling notarization ticket to disk image"
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl -a -t open --context context:primary-signature -vv "$DMG"
fi

log "Done"
printf 'Disk image: %s\n' "$DMG"
printf 'Library source: %s\nChecksum: %s\n' "$SOURCE_ARCHIVE" "$SOURCE_ARCHIVE.sha256"
if [[ "$SIGNING_MODE" == "developer-id" && -z "$NOTARY_PROFILE" ]]; then
    printf '\n%s\n' 'Note: Signed with Developer ID but not notarized yet.'
    printf '%s\n' 'To notarize and staple automatically, store a notarytool profile once:'
    printf '  %s\n' "xcrun notarytool store-credentials macmtp-notary --apple-id <you@example.com> --team-id $TEAM_ID"
    printf '%s\n' 'Then run:'
    printf '  %s\n' './Scripts/build-release-dmg.sh --notary-profile macmtp-notary'
fi
printf '\n%s\n' 'Distribute the disk image, source archive, and checksum together.'
