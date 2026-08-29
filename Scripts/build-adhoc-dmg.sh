#!/bin/bash
#
# Builds a universal Release app, signs it ad hoc, and packages it in a compact
# drag-to-install DMG.
# The resulting image is intended for development and direct testing only. It
# is not Developer ID signed or notarized, so every destination Mac must approve
# it through Gatekeeper and enable the File Provider extension manually.
#
# Usage:
#
#   ./Scripts/build-adhoc-dmg.sh [output.dmg]
#
# The default output is .build/dist/MacMTP-adhoc.dmg.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="$ROOT/.build/AdHocDerivedData"
APP="$DERIVED_DATA/Build/Products/Release/Mac MTP.app"
FILE_PROVIDER="$APP/Contents/PlugIns/MacMTPFileProvider.appex"
DIST="$ROOT/.build/dist"
LGPL_SOURCE="$DIST/lgpl-source"
DMG="${1:-$DIST/MacMTP-adhoc.dmg}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

if [[ "$DMG" != /* ]]; then
    DMG="$PWD/$DMG"
fi

for tool in xcodebuild codesign hdiutil ditto osascript; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool is missing: $tool"
done

[[ -x "$ROOT/Scripts/package-lgpl-source.sh" ]] ||
    fail "Scripts/package-lgpl-source.sh is missing or not executable"

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/macmtp-package.XXXXXX")"
STAGE="$TEMP_ROOT/stage"
TEMP_DMG="$TEMP_ROOT/MacMTP-adhoc.dmg"
READ_WRITE_DMG="$TEMP_ROOT/MacMTP-adhoc-rw.dmg"
MOUNT_POINT="/Volumes/Mac MTP"
mkdir -p "$STAGE"
ATTACHED=0
cleanup() {
    if [[ "$ATTACHED" -eq 1 ]]; then
        hdiutil detach "$MOUNT_POINT" -force >/dev/null 2>&1 || true
    fi
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

log "Building and signing universal ad-hoc Release app"
DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}" \
xcodebuild \
    -project "$ROOT/MacMTP.xcodeproj" \
    -scheme MacMTP \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$DERIVED_DATA" \
    ARCHS='arm64 x86_64' \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY=- \
    DEVELOPMENT_TEAM= \
    CODE_SIGNING_REQUIRED=YES \
    ENABLE_HARDENED_RUNTIME=NO \
    clean build

[[ -d "$APP" ]] || fail "build did not produce $APP"
[[ -d "$FILE_PROVIDER" ]] || fail "build did not produce $FILE_PROVIDER"
for dylib in libusb-1.0.0.dylib libmtp.9.dylib; do
    path="$APP/Contents/Frameworks/$dylib"
    [[ -f "$path" ]] || fail "embedded library is missing: $path"
done

log "Verifying app signature and architectures"
codesign --verify --deep --strict --verbose=2 "$APP"
file "$APP/Contents/MacOS/Mac MTP"

log "Building corresponding LGPL source archive"
"$ROOT/Scripts/package-lgpl-source.sh" "$LGPL_SOURCE"

shopt -s nullglob
source_archives=("$LGPL_SOURCE"/libmtp-*-macmtp-src.tar.gz)
source_checksums=("$LGPL_SOURCE"/libmtp-*-macmtp-src.tar.gz.sha256)
shopt -u nullglob
[[ "${#source_archives[@]}" -eq 1 ]] ||
    fail "expected exactly one LGPL source archive in $LGPL_SOURCE"
[[ "${#source_checksums[@]}" -eq 1 ]] ||
    fail "expected exactly one LGPL source checksum in $LGPL_SOURCE"

log "Staging disk image"
ditto "$APP" "$STAGE/Mac MTP.app"
ln -s /Applications "$STAGE/Applications"
mkdir -p "$STAGE/Open Source"
cp "${source_archives[0]}" "$STAGE/Open Source/"
cp "${source_checksums[0]}" "$STAGE/Open Source/"
codesign --verify --deep --strict --verbose=2 "$STAGE/Mac MTP.app"

log "Creating and styling disk image"
hdiutil create \
    -volname "Mac MTP" \
    -srcfolder "$STAGE" \
    -format UDRW \
    -ov \
    "$READ_WRITE_DMG" >/dev/null

[[ ! -e "$MOUNT_POINT" ]] ||
    fail "$MOUNT_POINT is already mounted; eject it before building the DMG"
hdiutil attach "$READ_WRITE_DMG" \
    -noautoopen >/dev/null
ATTACHED=1

osascript <<APPLESCRIPT
tell application "Finder"
    tell disk "Mac MTP"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set pathbar visible of container window to false
        set the bounds of container window to {120, 120, 780, 540}
        set theViewOptions to the icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 96
        set text size of theViewOptions to 13
        set position of item "Mac MTP.app" of container window to {170, 205}
        set position of item "Applications" of container window to {490, 205}
        set position of item "Open Source" of container window to {575, 320}
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$MOUNT_POINT" >/dev/null
ATTACHED=0

hdiutil convert "$READ_WRITE_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "$TEMP_DMG" >/dev/null
hdiutil verify "$TEMP_DMG"

mkdir -p "$(dirname "$DMG")"
mv -f "$TEMP_DMG" "$DMG"

log "Done"
printf 'Ad-hoc DMG: %s\n' "$DMG"
printf '%s\n' \
    'The destination Mac must approve the app in Privacy & Security and enable' \
    'Mac MTP under Login Items & Extensions -> File Providers.'
