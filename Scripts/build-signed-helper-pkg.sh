#!/bin/bash
#
# Builds a signed Mac MTP app and a signature-validated privileged mount
# helper, then packages both in a macOS installer. The installer is the
# supported boundary between the sandboxed GUI and the non-sandboxed daemon.
#
# Usage:
#
#   ./Scripts/build-signed-helper-pkg.sh [output.pkg]
#
# Verifies Vendor/ and writes the corresponding library source archive and
# checksum beside the installer. Distribute all three files together.
#
# Set MACMTP_INSTALLER_IDENTITY to a Developer ID Installer identity to sign
# the outer package. The app and helper are always signed with the same Apple
# Development/Developer ID Application identity selected by Xcode.
#
set -euo pipefail
export COPYFILE_DISABLE=1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"
DERIVED_DATA="$ROOT/.build/helper-package"
APP="$DERIVED_DATA/Build/Products/Release/Mac MTP.app"
DIST="$ROOT/.build/dist"
PKG="${1:-$DIST/MacMTP-with-helper.pkg}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

if [[ "$PKG" != /* ]]; then
    PKG="$PWD/$PKG"
fi
RELEASE_DIR="$(dirname "$PKG")"
SOURCE_ARCHIVE="$RELEASE_DIR/libmtp-$LIBMTP_VERSION-macmtp-src.tar.gz"

for tool in xcodebuild xcrun swiftc lipo codesign pkgbuild; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool is missing: $tool"
done

TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/macmtp-helper-package.XXXXXX")"
STAGE="$TEMP_ROOT/stage"
HELPER_ARM64="$TEMP_ROOT/helper-arm64"
HELPER_X86_64="$TEMP_ROOT/helper-x86_64"
COMPONENT_PLIST="$TEMP_ROOT/components.plist"
LAUNCHD_PLIST="$TEMP_ROOT/mount-helper.plist"
PACKAGE_SCRIPTS="$TEMP_ROOT/package-scripts"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# xcodebuild asks Launch Services to discover products in DerivedData. Leaving
# that registration behind gives FSKit two equally valid copies of the same
# module after the package is installed, and fskit_agent can then fail to
# resolve which extension task it should launch. The package is the supported
# install surface, so always retire the build-product registrations on exit.
cleanup() {
    if [[ -d "$APP/Contents/Extensions/MacMTPFSKit.appex" ]]; then
        /usr/bin/pluginkit -r "$APP/Contents/Extensions/MacMTPFSKit.appex" \
            >/dev/null 2>&1 || true
    fi
    if [[ -d "$DERIVED_DATA/Build/Products/Release/MacMTPFSKit.appex" ]]; then
        /usr/bin/pluginkit \
            -r "$DERIVED_DATA/Build/Products/Release/MacMTPFSKit.appex" \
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

log "Building the signed Release app"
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

APP_IDENTIFIER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
[[ -n "$APP_IDENTIFIER" ]] || fail "the built app has no bundle identifier"
LABEL="$APP_IDENTIFIER.mount-helper"
HELPER="$STAGE/Library/PrivilegedHelperTools/$LABEL"

SIGNING_IDENTITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Apple Development:.*\)$/\1/p' | head -1)"
if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Developer ID Application:.*\)$/\1/p' | head -1)"
fi
[[ -n "$SIGNING_IDENTITY" ]] || fail "could not determine the app signing identity"

log "Compiling the constrained universal mount helper"
mkdir -p "$(dirname "$HELPER")" "$STAGE/Library/LaunchDaemons" "$STAGE/Applications"
for arch in arm64 x86_64; do
    if [[ "$arch" == arm64 ]]; then
        output="$HELPER_ARM64"
    else
        output="$HELPER_X86_64"
    fi
    xcrun swiftc \
        -parse-as-library \
        -swift-version 6 \
        -O \
        -module-cache-path "$TEMP_ROOT/module-cache-$arch" \
        -target "$arch-apple-macos26.4" \
        -sdk "$SDK" \
        "$ROOT/Shared/MTPMountContract.swift" \
        "$ROOT/MacMTPMountHelper/main.swift" \
        -o "$output"
done
lipo -create "$HELPER_ARM64" "$HELPER_X86_64" -output "$HELPER"
codesign --force --options runtime --timestamp=none \
    --identifier "$LABEL" --sign "$SIGNING_IDENTITY" "$HELPER"

log "Staging app, helper, and launch daemon"
ditto "$APP" "$STAGE/Applications/Mac MTP.app"
sed "s/__MACMTP_HELPER_LABEL__/$LABEL/g" \
    "$ROOT/Packaging/mount-helper.plist.template" > "$LAUNCHD_PLIST"
cp "$LAUNCHD_PLIST" "$STAGE/Library/LaunchDaemons/$LABEL.plist"
mkdir -p "$PACKAGE_SCRIPTS"
sed "s/__MACMTP_HELPER_LABEL__/$LABEL/g" \
    "$ROOT/Packaging/Scripts/postinstall" > "$PACKAGE_SCRIPTS/postinstall"
chmod 755 "$PACKAGE_SCRIPTS/postinstall"
chmod 755 "$HELPER"
chmod 644 "$STAGE/Library/LaunchDaemons/$LABEL.plist"
# Do not turn harmless source extended attributes into AppleDouble `._` files
# throughout the installer payload.
xattr -cr "$STAGE"
codesign --verify --strict --verbose=2 "$HELPER"
codesign --verify --deep --strict --verbose=2 "$STAGE/Applications/Mac MTP.app"

# Component packages are relocatable by default. Since developers commonly
# have another Mac MTP build under DerivedData, Installer would otherwise
# "upgrade" that build copy and leave /Applications empty while still recording
# a successful receipt. Pin the application component to its payload path.
pkgbuild --analyze --root "$STAGE" "$COMPONENT_PLIST"
plutil -replace 0.BundleIsRelocatable -bool false "$COMPONENT_PLIST"

mkdir -p "$(dirname "$PKG")"
package_args=(
    --root "$STAGE"
    --component-plist "$COMPONENT_PLIST"
    --scripts "$PACKAGE_SCRIPTS"
    --identifier "$APP_IDENTIFIER.installer"
    --version "0.4.0"
    --ownership recommended
)

log "Building installer package"
if [[ -n "${MACMTP_INSTALLER_IDENTITY:-}" ]]; then
    pkgbuild "${package_args[@]}" --sign "$MACMTP_INSTALLER_IDENTITY" "$PKG"
else
    pkgbuild "${package_args[@]}" "$PKG"
fi

log "Done"
printf 'Installer package: %s\n' "$PKG"
printf 'Library source: %s\nChecksum: %s\n' "$SOURCE_ARCHIVE" "$SOURCE_ARCHIVE.sha256"
printf '%s\n' 'Distribute the installer, source archive, and checksum together.'
printf '%s\n' \
    'Opening this package invokes the standard macOS Installer, which asks an' \
    'administrator to approve installation of the narrowly scoped mount helper.'
