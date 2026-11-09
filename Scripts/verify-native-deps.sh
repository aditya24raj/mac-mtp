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
#   ./Scripts/verify-native-deps.sh --release-dir path/to/installer-directory
#
# With --release-dir, also requires the source archive and its valid checksum.
# Exits non-zero if any check fails, after reporting all checks.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"
VENDOR="$ROOT/Vendor"
RELEASE_DIR=""
if [[ "$#" -gt 0 ]]; then
    if [[ "$#" -ne 2 || "$1" != --release-dir || -z "$2" ]]; then
        printf 'Usage: %s [--release-dir directory]\n' "$0" >&2
        exit 2
    fi
    RELEASE_DIR="$2"
fi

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

    if [[ "$dylib" == "$LIBMTP_DYLIB" ]]; then
        for reason in close-session open-session-io; do
            if strings "$path" | grep -F "Suppressed USB reset: reason=$reason" >/dev/null; then
                check ok "$dylib includes the $reason reset fix"
            else
                check fail "$dylib lacks the $reason reset fix; rebuild native dependencies"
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

# The patches are the source we are obliged to distribute for our modified
# libmtp. They cannot be applied here -- that needs the tarball, and this runs
# without network -- but their absence, or a symbol claimed in the config that
# no patch actually adds, is visible from what is checked in.
patch_dir="$ROOT/$LIBMTP_PATCH_DIR"
patches=()
if [[ -d "$patch_dir" ]]; then
    while IFS= read -r found; do patches+=("$found"); done < <(find "$patch_dir" -maxdepth 1 -name '*.patch' | sort)
fi

if [[ "${#patches[@]}" -gt 0 ]]; then
    check ok "$LIBMTP_PATCH_DIR holds ${#patches[@]} patch(es)"
    for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
        if grep -qhx -- "+$symbol" "${patches[@]}"; then
            check ok "a patch adds $symbol to the export list"
        else
            check fail "$symbol is in LIBMTP_EXTRA_EXPORTS but no patch in $LIBMTP_PATCH_DIR adds it"
        fi
    done
else
    check fail "$LIBMTP_PATCH_DIR holds no patches, but LIBMTP_EXTRA_EXPORTS claims libmtp is modified"
fi

# Our LGPL disclosure. The NOTICE is generated from LIBMTP_EXTRA_EXPORTS, so if
# that list grew and the build was never re-run, the shipped notice understates
# what we changed.
if [[ -n "$(find "$ROOT/$LIBUSB_PATCH_DIR" -maxdepth 1 -name '*.patch' -print -quit 2>/dev/null)" ]]; then
    check ok "$LIBUSB_PATCH_DIR contains the Darwin control-transfer fix"
else
    check fail "$LIBUSB_PATCH_DIR holds no patches"
fi

notice="$VENDOR/licenses/NOTICE.txt"
if [[ -f "$notice" ]]; then
    check ok "NOTICE.txt is present"
    for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
        if grep -qF "$symbol" "$notice"; then
            check ok "NOTICE.txt discloses $symbol"
        else
            check fail "NOTICE.txt does not mention $symbol; re-run write-notice.sh"
        fi
    done
    for version in "$LIBMTP_VERSION" "$LIBUSB_VERSION"; do
        if grep -qF "$version" "$notice"; then
            check ok "NOTICE.txt names version $version"
        else
            check fail "NOTICE.txt does not name version $version; re-run write-notice.sh"
        fi
    done

    # Shipping a modified LGPL library obliges us to hand over its source. The
    # notice tells the reader to look for the archive next to the app, so the
    # name it gives has to be the name package-lgpl-source.sh actually writes.
    archive="libmtp-$LIBMTP_VERSION-macmtp-src.tar.gz"
    if grep -qF "$archive" "$notice"; then
        check ok "NOTICE.txt names $archive"
    else
        check fail "NOTICE.txt does not name $archive; re-run write-notice.sh"
    fi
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

# Source output is required for releases, not for an ordinary checkout/build.
if [[ -n "$RELEASE_DIR" ]]; then
    archive_root="libmtp-$LIBMTP_VERSION-macmtp-src"
    archive="$archive_root.tar.gz"
    archive_path="$RELEASE_DIR/$archive"
    checksum_path="$archive_path.sha256"
    if [[ -s "$archive_path" ]]; then
        check ok "release source archive is present"
        if [[ -s "$checksum_path" ]] &&
            [[ "$(cat "$checksum_path")" == "$(cd "$RELEASE_DIR" && shasum -a 256 "$archive")" ]]; then
            check ok "release source checksum matches (with a portable filename)"
        else
            check fail "release source checksum is missing or does not match $archive"
        fi
        if members="$(tar -tzf "$archive_path")"; then
            for entry in README.txt rebuild.sh COPYING COPYING.libusb \
                "libmtp-$LIBMTP_VERSION/configure" "libmtp-$LIBMTP_VERSION/src/libmtp.sym" \
                "libusb-$LIBUSB_VERSION/configure"; do
                if grep -Fx -- "$archive_root/$entry" <<<"$members" >/dev/null; then
                    check ok "release source contains $entry"
                else
                    check fail "release source is missing $entry"
                fi
            done
            for patch_file in "${patches[@]}"; do
                entry="$archive_root/patches/${patch_file##*/}"
                if grep -Fx -- "$entry" <<<"$members" >/dev/null &&
                    tar -xOf "$archive_path" "$entry" | cmp -s "$patch_file" -; then
                    check ok "release source includes matching ${patch_file##*/}"
                else
                    check fail "release source patch is missing or differs: ${patch_file##*/}"
                fi
            done
            for patch_file in "$ROOT/$LIBUSB_PATCH_DIR"/*.patch; do
                entry="$archive_root/libusb-patches/${patch_file##*/}"
                if grep -Fx -- "$entry" <<<"$members" >/dev/null &&
                    tar -xOf "$archive_path" "$entry" | cmp -s "$patch_file" -; then
                    check ok "release source includes matching ${patch_file##*/}"
                else
                    check fail "release source patch is missing or differs: ${patch_file##*/}"
                fi
            done
        else
            check fail "release source archive cannot be read"
        fi
    else
        check fail "release source archive is missing or empty: $archive_path"
    fi
fi

if [[ "$failed" -eq 0 ]]; then
    printf '\nVendor/ matches what Scripts/native-deps-config.sh describes.\n'
    if [[ -n "$RELEASE_DIR" ]]; then
        printf 'Release source archive and checksum are valid.\n'
    fi
else
    printf '\nerror: dependency or release-source verification failed.\n' >&2
    printf 'Repair the failed checks above before building or distributing.\n' >&2
    exit 1
fi
