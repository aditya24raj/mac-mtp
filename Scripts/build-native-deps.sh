#!/bin/bash
#
# Builds the vendored libusb and libmtp dylibs in Vendor/.
#
# The app links these instead of Homebrew's static archives so that a release
# build is universal, is built against our own deployment target, and does not
# depend on a path that only exists on a developer's machine. Both libraries
# are LGPL-2.1-or-later: shipping them as dylibs is what lets a user relink the
# app against a modified copy, and this script plus the pinned tarballs below
# are the instructions for doing so.
#
# Run it after changing a pinned version. Vendor/ is checked in, so a plain
# checkout builds without autotools, without network access, and without
# Homebrew.
#
#   ./Scripts/build-native-deps.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Pinned versions, checksums, archs and dylib names. Shared with
# verify-native-deps.sh so the two cannot disagree about what we ship.
source "$ROOT/Scripts/native-deps-config.sh"

WORK="$ROOT/.build/native-deps"
CACHE="$WORK/tarballs"
VENDOR="$ROOT/Vendor"

export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

# fetch <url> <sha256> <filename>
fetch() {
    local url="$1" expected="$2" file="$CACHE/$3"
    if [[ ! -f "$file" ]]; then
        log "Downloading $3"
        curl --fail --location --silent --show-error --output "$file.partial" "$url"
        mv "$file.partial" "$file"
    fi
    local actual
    actual="$(shasum -a 256 "$file" | cut -d' ' -f1)"
    [[ "$actual" == "$expected" ]] || fail "checksum mismatch for $3
  expected $expected
  actual   $actual"
}

# unpack <filename> <expected-directory-name>
unpack() {
    local file="$CACHE/$1" dir="$WORK/src/$2"
    rm -rf "$dir"
    mkdir -p "$WORK/src"
    tar -xf "$file" -C "$WORK/src"
    [[ -d "$dir" ]] || fail "expected $file to unpack to $dir"
}

# apply_libmtp_patches <unpacked-source-directory>
#
# We ship a modified libmtp, and the modification is checked in as a patch
# rather than as an edit performed here: the LGPL obliges us to hand over the
# source we actually built, and a patch file is that source, reviewable in a
# diff and shippable by package-lgpl-source.sh. A build step that rewrote the
# file in place would leave the change existing only inside this script.
#
# Patches apply in sorted order and must apply cleanly -- a fuzzy or reversed
# application against a bumped LIBMTP_VERSION is exactly the silent drift the
# checksums exist to prevent.
apply_libmtp_patches() {
    local dir="$1" patch_dir="$ROOT/$LIBMTP_PATCH_DIR" patch_file
    local -a patches=()

    while IFS= read -r patch_file; do
        patches+=("$patch_file")
    done < <(find "$patch_dir" -maxdepth 1 -name '*.patch' | sort)

    [[ "${#patches[@]}" -gt 0 ]] || fail "no patches found in $LIBMTP_PATCH_DIR"

    for patch_file in "${patches[@]}"; do
        log "Applying ${patch_file##*/}"

        # Checked before applying, so a patch that does not fit leaves no .rej
        # files behind in the tree and gets a message that says which of the
        # two ways it failed. unpack() removes the source directory first, so
        # an already-applied patch means the same patch is checked in twice,
        # not that the build is being re-run.
        if ! patch -p1 -d "$dir" --forward --dry-run --silent <"$patch_file" >/dev/null 2>&1; then
            if patch -p1 -d "$dir" --reverse --dry-run --silent <"$patch_file" >/dev/null 2>&1; then
                fail "${patch_file##*/} is already applied; is it checked in twice?"
            fi
            fail "${patch_file##*/} does not apply to libmtp $LIBMTP_VERSION"
        fi

        patch -p1 -d "$dir" --forward --no-backup-if-mismatch <"$patch_file" ||
            fail "${patch_file##*/} failed to apply after a clean dry run"
    done

    # The patches are the mechanism; LIBMTP_EXTRA_EXPORTS is what the LGPL
    # notice and verify-native-deps.sh promise. If someone adds a symbol to
    # that list and forgets the patch, stop here rather than shipping a notice
    # that overstates what we changed.
    local symbol
    for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
        grep -qx "$symbol" "$dir/src/libmtp.sym" ||
            fail "$symbol is in LIBMTP_EXTRA_EXPORTS but no patch adds it to src/libmtp.sym"
    done
}

rm -rf "$WORK/src" "$WORK/stage"
mkdir -p "$CACHE" "$WORK/src" "$WORK/stage"

fetch "$LIBUSB_URL" "$LIBUSB_SHA256" "libusb-$LIBUSB_VERSION.tar.bz2"
fetch "$LIBMTP_URL" "$LIBMTP_SHA256" "libmtp-$LIBMTP_VERSION.tar.gz"

for arch in "${ARCHS[@]}"; do
    stage="$WORK/stage/$arch"
    host="$arch-apple-darwin"
    flags="-arch $arch -mmacosx-version-min=$DEPLOYMENT_TARGET"
    mkdir -p "$stage"

    # Both packages ship a generated configure, so nothing here needs autoconf,
    # automake, libtool, or gettext.
    log "Building libusb $LIBUSB_VERSION for $arch"
    unpack "libusb-$LIBUSB_VERSION.tar.bz2" "libusb-$LIBUSB_VERSION"
    (
        cd "$WORK/src/libusb-$LIBUSB_VERSION"
        for patch_file in "$ROOT/$LIBUSB_PATCH_DIR"/*.patch; do
            patch -p1 --forward --dry-run --silent <"$patch_file" >/dev/null ||
                fail "${patch_file##*/} does not apply to libusb $LIBUSB_VERSION"
            patch -p1 --forward --no-backup-if-mismatch <"$patch_file"
        done
        ./configure --host="$host" --prefix="$stage" \
            --disable-static --enable-shared \
            --disable-examples-build --disable-tests-build \
            CFLAGS="$flags" LDFLAGS="$flags" >"$WORK/libusb-$arch-configure.log" 2>&1 ||
            { tail -40 "$WORK/libusb-$arch-configure.log"; fail "libusb configure failed for $arch"; }
        make -j"$(sysctl -n hw.ncpu)" >"$WORK/libusb-$arch-build.log" 2>&1 ||
            { tail -40 "$WORK/libusb-$arch-build.log"; fail "libusb build failed for $arch"; }
        make install >>"$WORK/libusb-$arch-build.log" 2>&1
    )

    # mtpz needs libgcrypt, which we would then have to vendor and license too.
    # --with-udev is Linux hotplug rules we have no use for on macOS.
    log "Building libmtp $LIBMTP_VERSION for $arch"
    unpack "libmtp-$LIBMTP_VERSION.tar.gz" "libmtp-$LIBMTP_VERSION"
    (
        cd "$WORK/src/libmtp-$LIBMTP_VERSION"

        apply_libmtp_patches "$PWD"

        # Passing the libusb flags directly means configure never invokes
        # pkg-config, so contributors do not need it installed.
        ./configure --host="$host" --prefix="$stage" \
            --disable-static --enable-shared \
            --disable-mtpz --with-udev=no --disable-doxygen \
            LIBUSB_CFLAGS="-I$stage/include/libusb-1.0" \
            LIBUSB_LIBS="-L$stage/lib -lusb-1.0" \
            CFLAGS="$flags" LDFLAGS="$flags" >"$WORK/libmtp-$arch-configure.log" 2>&1 ||
            { tail -40 "$WORK/libmtp-$arch-configure.log"; fail "libmtp configure failed for $arch"; }
        make -j"$(sysctl -n hw.ncpu)" >"$WORK/libmtp-$arch-build.log" 2>&1 ||
            { tail -40 "$WORK/libmtp-$arch-build.log"; fail "libmtp build failed for $arch"; }
        make install >>"$WORK/libmtp-$arch-build.log" 2>&1
    )
done

log "Assembling universal dylibs"
rm -rf "$VENDOR/lib" "$VENDOR/include"
mkdir -p "$VENDOR/lib" "$VENDOR/include/libusb-1.0"

for dylib in "$LIBUSB_DYLIB" "$LIBMTP_DYLIB"; do
    inputs=()
    for arch in "${ARCHS[@]}"; do inputs+=("$WORK/stage/$arch/lib/$dylib"); done
    lipo -create "${inputs[@]}" -output "$VENDOR/lib/$dylib"
done

# The staged builds record absolute install names. Rewrite them so the app
# resolves both libraries out of its own Frameworks directory, and give libmtp
# an rpath to find libusb sitting beside it.
install_name_tool -id "@rpath/$LIBUSB_DYLIB" "$VENDOR/lib/$LIBUSB_DYLIB"
install_name_tool -id "@rpath/$LIBMTP_DYLIB" "$VENDOR/lib/$LIBMTP_DYLIB"
for arch in "${ARCHS[@]}"; do
    install_name_tool -change "$WORK/stage/$arch/lib/$LIBUSB_DYLIB" \
        "@rpath/$LIBUSB_DYLIB" "$VENDOR/lib/$LIBMTP_DYLIB" 2>/dev/null || true
done
install_name_tool -add_rpath "@loader_path" "$VENDOR/lib/$LIBMTP_DYLIB"

# Xcode re-signs these with the team identity when it embeds them, but an
# ad-hoc signature keeps the checked-in copies loadable and keeps the
# install_name_tool edits from leaving an invalid one behind.
for dylib in "$LIBUSB_DYLIB" "$LIBMTP_DYLIB"; do
    codesign --force --sign - --timestamp=none "$VENDOR/lib/$dylib" 2>/dev/null
done

# Convenience symlinks so -lmtp and -lusb-1.0 resolve.
ln -sf "$LIBMTP_DYLIB" "$VENDOR/lib/libmtp.dylib"
ln -sf "$LIBUSB_DYLIB" "$VENDOR/lib/libusb-1.0.dylib"

cp "$WORK/stage/${ARCHS[0]}/include/libmtp.h" "$VENDOR/include/libmtp.h"
cp "$WORK/stage/${ARCHS[0]}/include/libusb-1.0/libusb.h" "$VENDOR/include/libusb-1.0/libusb.h"

# We redistribute both libraries in binary form, so their license texts travel
# with them, and the notice that describes our modification is written from the
# same pinned config the build just used.
mkdir -p "$VENDOR/licenses"
cp "$WORK/src/libmtp-$LIBMTP_VERSION/COPYING" "$VENDOR/licenses/libmtp-COPYING"
cp "$WORK/src/libusb-$LIBUSB_VERSION/COPYING" "$VENDOR/licenses/libusb-COPYING"
"$ROOT/Scripts/write-notice.sh"

# The same checks CI and anyone reviewing a Vendor/ change can run on their own.
"$ROOT/Scripts/verify-native-deps.sh" || fail "verification failed; Vendor/ was not updated cleanly"

log "Done. Vendor/lib and Vendor/include are ready to commit."
ls -la "$VENDOR/lib"
