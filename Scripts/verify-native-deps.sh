#!/bin/bash
#
# Checks that the committed Vendor/ dylibs are still the ones the build script
# describes.
#
# build-native-deps.sh verifies its output at the moment it runs, but after
# that the binaries in Vendor/lib are just bytes in git. Nothing on a later
# build re-checks them, so the two can drift apart: a one-off local dylib
# dropped in for debugging and committed by accident, a pinned version bumped
# in native-deps-config.sh without re-running the build, a bad merge. Each of
# those still builds and links -- it fails when someone plugs in a phone, or,
# in the NOTICE case, ships an LGPL disclosure that no longer matches the
# library it describes.
#
# This does not rebuild anything and needs no network, autotools, or Homebrew.
# It reads what is checked in.
#
#   ./Scripts/verify-native-deps.sh
#
# Exits non-zero on the first thing that does not hold, having printed every
# check either way.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"
VENDOR="$ROOT/Vendor"

failed=0
check() {
    if [[ "$1" == "ok" ]]; then printf '  ok   %s\n' "$2"; else printf '  FAIL %s\n' "$2"; failed=1; fi
}

printf '==> Verifying %s\n' "${VENDOR#"$ROOT"/}"

for dylib in "$LIBUSB_DYLIB" "$LIBMTP_DYLIB"; do
    path="$VENDOR/lib/$dylib"

    if [[ ! -f "$path" ]]; then
        check fail "$dylib is missing from Vendor/lib"
        continue
    fi

    for arch in "${ARCHS[@]}"; do
        if lipo -archs "$path" | tr ' ' '\n' | grep -qx "$arch"; then
            check ok "$dylib contains $arch"
        else
            check fail "$dylib is missing $arch (has: $(lipo -archs "$path"))"
        fi

        # A slice built against a newer SDK's minimum would link here and fail
        # on the macOS versions we claim to support.
        minos="$(otool -arch "$arch" -l "$path" | awk '/minos/ {print $2; exit}')"
        if [[ "$minos" == "$DEPLOYMENT_TARGET" ]]; then
            check ok "$dylib $arch targets macOS $minos"
        else
            check fail "$dylib $arch targets macOS ${minos:-unknown}, expected $DEPLOYMENT_TARGET"
        fi
    done

    if [[ "$(otool -D "$path" | tail -1)" == "@rpath/$dylib" ]]; then
        check ok "$dylib install name is @rpath/$dylib"
    else
        check fail "$dylib install name is $(otool -D "$path" | tail -1)"
    fi

    # Anything outside @rpath and the system is a path that will not exist on a
    # user's machine -- the whole problem the build script exists to fix.
    # otool -L prints a header line per architecture slice, so take only the
    # indented dependency lines.
    strays="$(otool -L "$path" | awk '/^\t/ {print $1}' | sort -u |
        grep -v -e "^@rpath/" -e "^/usr/lib/" -e "^/System/Library/" || true)"
    if [[ -z "$strays" ]]; then
        check ok "$dylib has no absolute non-system dependencies"
    else
        check fail "$dylib links $(echo "$strays" | tr '\n' ' ')"
    fi

    if [[ "$dylib" == "$LIBMTP_DYLIB" ]]; then
        for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
            if nm -gU "$path" | grep -q " _$symbol$"; then
                check ok "$dylib exports $symbol"
            else
                check fail "$dylib does not export $symbol"
            fi
        done
    fi

    if codesign --verify "$path" 2>/dev/null; then
        check ok "$dylib signature is valid"
    else
        check fail "$dylib signature is invalid"
    fi
done

# The headers the app compiles against travel with the dylibs; a version bump
# that updated one and not the other is a compile against the wrong ABI.
for header in "include/libmtp.h" "include/libusb-1.0/libusb.h"; do
    if [[ -s "$VENDOR/$header" ]]; then
        check ok "Vendor/$header is present"
    else
        check fail "Vendor/$header is missing or empty"
    fi
done

# Our LGPL disclosure. The NOTICE is generated from LIBMTP_EXTRA_EXPORTS, so if
# that list grew and the build was never re-run, the shipped notice understates
# what we changed.
notice="$VENDOR/licenses/NOTICE.txt"
if [[ -f "$notice" ]]; then
    check ok "NOTICE.txt is present"
    for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
        if grep -qF "$symbol" "$notice"; then
            check ok "NOTICE.txt discloses $symbol"
        else
            check fail "NOTICE.txt does not mention $symbol; re-run build-native-deps.sh"
        fi
    done
    for version in "$LIBMTP_VERSION" "$LIBUSB_VERSION"; do
        if grep -qF "$version" "$notice"; then
            check ok "NOTICE.txt names version $version"
        else
            check fail "NOTICE.txt does not name version $version; re-run build-native-deps.sh"
        fi
    done
else
    check fail "NOTICE.txt is missing from Vendor/licenses"
fi

for license in "libmtp-COPYING" "libusb-COPYING"; do
    if [[ -s "$VENDOR/licenses/$license" ]]; then
        check ok "$license is present"
    else
        check fail "$license is missing or empty"
    fi
done

if [[ "$failed" -eq 0 ]]; then
    printf '\nVendor/ matches what Scripts/native-deps-config.sh describes.\n'
else
    printf '\nerror: Vendor/ does not match Scripts/native-deps-config.sh.\n' >&2
    printf 'Re-run ./Scripts/build-native-deps.sh and commit the result.\n' >&2
    exit 1
fi
