#!/bin/bash
#
# Builds the LGPL source archive that ships alongside a Mac MTP release.
#
# We distribute a modified libmtp in binary form, which obliges us to hand over
# the source we built it from -- the pinned upstream release, our patches, and
# the scripts that turn one into the other. Pointing at upstream is not enough
# on its own: upstream ships the unmodified library, and the modification is
# ours to distribute.
#
# The archive this produces is meant to travel with the binary -- inside the
# distribution, beside the signed installer. Source accompanying the binary discharges the
# obligation outright, with nothing left hosted that has to keep resolving for
# as long as the build is in someone's hands.
#
# Distribute the resulting archive and checksum alongside
# the signed installer. Other release pipelines must likewise
# ship both files wherever they hand over the binary.
#
#   ./Scripts/package-lgpl-source.sh [output-directory]
#
# Defaults to .build/lgpl-source. Needs network access the first time, to fetch
# the upstream tarballs; afterwards it reuses the same cache the build script
# fills.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/Scripts/native-deps-config.sh"

OUT="${1:-$ROOT/.build/lgpl-source}"
WORK="$ROOT/.build/native-deps"
CACHE="$WORK/tarballs"
STAGE="$WORK/source-package"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

# The same fetch the build script uses, and deliberately the same cache: the
# archive must be built from the identical bytes the dylibs were built from,
# and a checksum that matches is what says so.
fetch() {
    local url="$1" expected="$2" file="$CACHE/$3"
    mkdir -p "$CACHE"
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

NAME="libmtp-$LIBMTP_VERSION-macmtp-src"

rm -rf "$STAGE"
mkdir -p "$STAGE/$NAME" "$OUT"
# tar is invoked from inside $STAGE for reproducible member names, so keep the
# destination absolute even when the caller supplied a relative output path.
OUT="$(cd "$OUT" && pwd)"
ARCHIVE="$OUT/$NAME.tar.gz"

fetch "$LIBMTP_URL" "$LIBMTP_SHA256" "libmtp-$LIBMTP_VERSION.tar.gz"
fetch "$LIBUSB_URL" "$LIBUSB_SHA256" "libusb-$LIBUSB_VERSION.tar.bz2"

log "Unpacking sources"
tar -xf "$CACHE/libmtp-$LIBMTP_VERSION.tar.gz" -C "$STAGE/$NAME"
tar -xf "$CACHE/libusb-$LIBUSB_VERSION.tar.bz2" -C "$STAGE/$NAME"
SRC="$STAGE/$NAME/libmtp-$LIBMTP_VERSION"
[[ -d "$SRC" ]] || fail "libmtp tarball did not unpack to libmtp-$LIBMTP_VERSION"
[[ -d "$STAGE/$NAME/libusb-$LIBUSB_VERSION" ]] ||
    fail "libusb tarball did not unpack to libusb-$LIBUSB_VERSION"

# Applied here rather than shipped only as loose patches, so that what a
# recipient extracts is the tree we compiled, buildable with a plain
# ./configure && make. The patches travel alongside it as well, because seeing
# what we changed should not require diffing against a second download.
mkdir -p "$STAGE/$NAME/patches"
shopt -s nullglob
patches=("$ROOT/$LIBMTP_PATCH_DIR"/*.patch)
shopt -u nullglob
[[ "${#patches[@]}" -gt 0 ]] || fail "no patches found in $LIBMTP_PATCH_DIR"

for patch_file in "${patches[@]}"; do
    log "Applying ${patch_file##*/}"
    patch -p1 -d "$SRC" --forward --no-backup-if-mismatch <"$patch_file" ||
        fail "${patch_file##*/} does not apply to libmtp $LIBMTP_VERSION"
    cp "$patch_file" "$STAGE/$NAME/patches/"
done

mkdir -p "$STAGE/$NAME/libusb-patches"
for patch_file in "$ROOT/$LIBUSB_PATCH_DIR"/*.patch; do
    log "Applying ${patch_file##*/}"
    patch -p1 -d "$STAGE/$NAME/libusb-$LIBUSB_VERSION" --forward --no-backup-if-mismatch <"$patch_file" ||
        fail "${patch_file##*/} does not apply to libusb $LIBUSB_VERSION"
    cp "$patch_file" "$STAGE/$NAME/libusb-patches/"
done

for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
    grep -qx "$symbol" "$SRC/src/libmtp.sym" ||
        fail "packaged source does not export $symbol; it does not match what we ship"
done

# Keep the archive's build recipe independent of the repository. In particular,
# do not copy build-native-deps.sh: it expects Scripts/ and Vendor/ paths which
# deliberately do not exist in this archive, and it would reapply patches to a
# tree which is already patched above.
cat >"$STAGE/$NAME/rebuild.sh" <<BUILD_VERSIONS
#!/bin/bash
set -euo pipefail

LIBMTP_VERSION="$LIBMTP_VERSION"
LIBUSB_VERSION="$LIBUSB_VERSION"
DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
LIBMTP_DYLIB="$LIBMTP_DYLIB"
LIBUSB_DYLIB="$LIBUSB_DYLIB"
ARCHS=(${ARCHS[*]})
BUILD_VERSIONS
cat >>"$STAGE/$NAME/rebuild.sh" <<'BUILD_SCRIPT'

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${BUILD_DIR:-$ROOT/.build}"
OUT="${1:-$ROOT/rebuilt}"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nerror: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" ]] || fail "this recipe builds the shipped macOS dylibs and must run on macOS"
[[ -d "$ROOT/libmtp-$LIBMTP_VERSION" ]] || fail "libmtp source is missing from the archive"
[[ -d "$ROOT/libusb-$LIBUSB_VERSION" ]] || fail "libusb source is missing from the archive"
grep -qx ptp_mtp_getobjectproplist_generic "$ROOT/libmtp-$LIBMTP_VERSION/src/libmtp.sym" ||
    fail "the packaged libmtp source does not contain the Mac MTP export"

export MACOSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
[[ "$WORK" != "/" && "$WORK" != "$ROOT" ]] || fail "BUILD_DIR must be a dedicated build directory"
rm -rf "$WORK"
mkdir -p "$WORK/src" "$WORK/stage" "$OUT/lib" "$OUT/include/libusb-1.0"

for arch in "${ARCHS[@]}"; do
    stage="$WORK/stage/$arch"
    flags="-arch $arch -mmacosx-version-min=$DEPLOYMENT_TARGET"
    usb_src="$WORK/src/libusb-$arch"
    mtp_src="$WORK/src/libmtp-$arch"
    mkdir -p "$stage"
    cp -R "$ROOT/libusb-$LIBUSB_VERSION" "$usb_src"
    cp -R "$ROOT/libmtp-$LIBMTP_VERSION" "$mtp_src"

    log "Building libusb $LIBUSB_VERSION for $arch"
    (
        cd "$usb_src"
        ./configure --host="$arch-apple-darwin" --prefix="$stage" \
            --disable-static --enable-shared \
            --disable-examples-build --disable-tests-build \
            CFLAGS="$flags" LDFLAGS="$flags"
        make -j"$(sysctl -n hw.ncpu)"
        make install
    )

    log "Building patched libmtp $LIBMTP_VERSION for $arch"
    (
        cd "$mtp_src"
        ./configure --host="$arch-apple-darwin" --prefix="$stage" \
            --disable-static --enable-shared --disable-mtpz \
            --with-udev=no --disable-doxygen \
            LIBUSB_CFLAGS="-I$stage/include/libusb-1.0" \
            LIBUSB_LIBS="-L$stage/lib -lusb-1.0" \
            CFLAGS="$flags" LDFLAGS="$flags"
        make -j"$(sysctl -n hw.ncpu)"
        make install
    )
done

log "Assembling universal dylibs in $OUT"
for dylib in "$LIBUSB_DYLIB" "$LIBMTP_DYLIB"; do
    inputs=()
    for arch in "${ARCHS[@]}"; do inputs+=("$WORK/stage/$arch/lib/$dylib"); done
    lipo -create "${inputs[@]}" -output "$OUT/lib/$dylib"
done

install_name_tool -id "@rpath/$LIBUSB_DYLIB" "$OUT/lib/$LIBUSB_DYLIB"
install_name_tool -id "@rpath/$LIBMTP_DYLIB" "$OUT/lib/$LIBMTP_DYLIB"
for arch in "${ARCHS[@]}"; do
    install_name_tool -change "$WORK/stage/$arch/lib/$LIBUSB_DYLIB" \
        "@rpath/$LIBUSB_DYLIB" "$OUT/lib/$LIBMTP_DYLIB" 2>/dev/null || true
done
install_name_tool -add_rpath "@loader_path" "$OUT/lib/$LIBMTP_DYLIB"

for dylib in "$LIBUSB_DYLIB" "$LIBMTP_DYLIB"; do
    codesign --force --sign - --timestamp=none "$OUT/lib/$dylib" 2>/dev/null
done
ln -sf "$LIBMTP_DYLIB" "$OUT/lib/libmtp.dylib"
ln -sf "$LIBUSB_DYLIB" "$OUT/lib/libusb-1.0.dylib"
cp "$WORK/stage/${ARCHS[0]}/include/libmtp.h" "$OUT/include/libmtp.h"
cp "$WORK/stage/${ARCHS[0]}/include/libusb-1.0/libusb.h" "$OUT/include/libusb-1.0/libusb.h"

log "Done"
printf 'Rebuilt libraries and headers are in %s\n' "$OUT"
BUILD_SCRIPT
chmod +x "$STAGE/$NAME/rebuild.sh"

cat >"$STAGE/$NAME/README.txt" <<README
Mac MTP -- source for the libmtp it ships
=========================================

Mac MTP includes libmtp $LIBMTP_VERSION, licensed under the GNU Lesser
General Public License, version 2.1 or later, and modified as described below.
This archive is the complete corresponding source for the copy of that library
inside the app, provided to satisfy section 6 of the LGPL.

  libmtp-$LIBMTP_VERSION/
      the upstream release with our patches applied
  libusb-$LIBUSB_VERSION/
      the upstream source with our Darwin control-transfer guard applied
  patches/ and libusb-patches/
      those patches on their own
  rebuild.sh
      a self-contained recipe for rebuilding the universal dylibs

Upstream release
----------------

  $LIBMTP_URL
  sha256  $LIBMTP_SHA256

Modification
------------

The libmtp patches suppress automatic USB resets on macOS during session close
and failed session opening, log both reasons, and close failed handles. The
libusb patch rejects control transfers when its Darwin device interface is gone.
The libmtp patches also add these symbols to the export list in
src/libmtp.sym, which upstream restricts to the public LIBMTP_* API:

$(printf -- '  %s\n' "${LIBMTP_EXTRA_EXPORTS[@]}")

Mac MTP calls that entry point for a depth-one bulk property query. Asking for
each object's properties one at a time instead costs roughly thirty times as
much on a large folder.

Building
--------

  ./rebuild.sh

This builds libusb and the already-patched libmtp source for ${ARCHS[*]} against
macOS $DEPLOYMENT_TARGET, combines the architecture slices, rewrites their
install names to @rpath, and writes the result to rebuilt/. It needs the macOS
command-line developer tools, but no Mac MTP checkout or network access.

Replacing the library in the app
--------------------------------

libmtp ships as a shared library at
Mac MTP.app/Contents/Frameworks/$LIBMTP_DYLIB, so a build of your own can be
dropped in its place. Give it the install name
@rpath/$LIBMTP_DYLIB. A release build of the app is code-signed, so after
replacing the library you will need to re-sign the app bundle for macOS to
load it.

libusb
------

Mac MTP also includes libusb $LIBUSB_VERSION, LGPL-2.1-or-later, with the Darwin guard
described above.
Its complete patched source is included in libusb-$LIBUSB_VERSION/:

  $LIBUSB_URL
  sha256  $LIBUSB_SHA256
README

cp "$ROOT/Vendor/licenses/libmtp-COPYING" "$STAGE/$NAME/COPYING"
cp "$ROOT/Vendor/licenses/libusb-COPYING" "$STAGE/$NAME/COPYING.libusb"

log "Writing $NAME.tar.gz"
rm -f "$ARCHIVE"
# Sorted, with fixed ownership and timestamps, so rebuilding the archive from
# the same inputs gives the same bytes and a release can be checked against it.
( cd "$STAGE" && COPYFILE_DISABLE=1 tar \
    --uid 0 --gid 0 --numeric-owner \
    --format ustar \
    -czf "$ARCHIVE" "$NAME" )

# Recorded against the bare file name, so the checksum file stays valid next to
# the archive on a release page rather than naming a path on this machine.
( cd "$OUT" && shasum -a 256 "$NAME.tar.gz" >"$NAME.tar.gz.sha256" )

log "Done"
printf '  %s\n  %s\n\n' "$ARCHIVE" "$ARCHIVE.sha256"
cat "$ARCHIVE.sha256"
cat <<'NEXT'

Ship both beside the signed installer, or wherever the binary is
handed over. The LGPL obligation is discharged by the source accompanying the
binary, so nothing here has to stay hosted anywhere.

This script only creates the archive. Release pipelines must place it and its
checksum alongside the signed installer.
NEXT
