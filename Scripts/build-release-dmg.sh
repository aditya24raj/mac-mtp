#!/bin/bash
#
# Builds a signed universal Mac MTP.app and packages it in a drag-to-Applications
# DMG alongside the corresponding LGPL library source archive and checksum.
#
# Usage:
#
#   ./Scripts/build-release-dmg.sh [output.dmg]
#
# Verifies Vendor/ and writes the corresponding library source archive and
# checksum beside the DMG. Distribute all three files together.
#
set -euo pipefail
export COPYFILE_DISABLE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"
DERIVED_DATA="$ROOT/.build/release-dmg"
APP="$DERIVED_DATA/Build/Products/Release/Mac MTP.app"
DIST="$ROOT/.build/dist"
DMG="${1:-$DIST/MacMTP.dmg}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

if [[ "$DMG" != /* ]]; then
    DMG="$PWD/$DMG"
fi
RELEASE_DIR="$(dirname "$DMG")"
SOURCE_ARCHIVE="$RELEASE_DIR/libmtp-$LIBMTP_VERSION-macmtp-src.tar.gz"

for tool in xcodebuild codesign hdiutil ditto; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool is missing: $tool"
done

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/macmtp-release-dmg.XXXXXX")"
STAGE="$TEMP_ROOT/stage"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Retire the DerivedData build registration so only the installed /Applications
# copy remains registered as the active FSKit module.
cleanup() {
    if [[ -d "$APP/Contents/Extensions/MacMTPFSKit.appex" ]]; then
        /usr/bin/pluginkit -r "$APP/Contents/Extensions/MacMTPFSKit.appex" \
            >/dev/null 2>&1 || true
    fi
    if [[ -d "$APP" ]]; then
        "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

log "Verifying vendored dependencies"
"$ROOT/Scripts/verify-native-deps.sh"

log "Packaging corresponding library source"
"$ROOT/Scripts/package-lgpl-source.sh" "$RELEASE_DIR"
"$ROOT/Scripts/verify-native-deps.sh" --release-dir "$RELEASE_DIR"

log "Building the signed universal Release app"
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

[[ -d "$APP" ]] || fail "build did not produce $APP"

log "Staging DMG contents"
mkdir -p "$STAGE" "$(dirname "$DMG")"
ditto "$APP" "$STAGE/Mac MTP.app"
ln -s /Applications "$STAGE/Applications"
xattr -cr "$STAGE/Mac MTP.app"
codesign --verify --deep --strict --verbose=2 "$STAGE/Mac MTP.app"

log "Creating disk image"
rm -f "$DMG"
hdiutil create \
    -volname "Mac MTP" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG"

log "Done"
printf 'Disk image: %s\n' "$DMG"
printf 'Library source: %s\nChecksum: %s\n' "$SOURCE_ARCHIVE" "$SOURCE_ARCHIVE.sha256"
printf '%s\n' 'Distribute the disk image, source archive, and checksum together.'
