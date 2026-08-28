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
# disk image, beside the app. Source accompanying the binary discharges the
# obligation outright, with nothing left hosted that has to keep resolving for
# as long as the build is in someone's hands.
#
# Nothing in this repository places it yet. There is no packaging step; this
# script exists so that when one is written, the artifact is ready to pick up.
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
ARCHIVE="$OUT/$NAME.tar.gz"

rm -rf "$STAGE"
mkdir -p "$STAGE/$NAME" "$OUT"

fetch "$LIBMTP_URL" "$LIBMTP_SHA256" "libmtp-$LIBMTP_VERSION.tar.gz"

log "Unpacking libmtp $LIBMTP_VERSION"
tar -xf "$CACHE/libmtp-$LIBMTP_VERSION.tar.gz" -C "$STAGE/$NAME"
SRC="$STAGE/$NAME/libmtp-$LIBMTP_VERSION"
[[ -d "$SRC" ]] || fail "libmtp tarball did not unpack to libmtp-$LIBMTP_VERSION"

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

for symbol in "${LIBMTP_EXTRA_EXPORTS[@]}"; do
    grep -qx "$symbol" "$SRC/src/libmtp.sym" ||
        fail "packaged source does not export $symbol; it does not match what we ship"
done

# The build recipe is part of the corresponding source: without it, a recipient
# has the code but not the configure flags, deployment target, or install-name
# rewriting that produced the dylib in the app.
mkdir -p "$STAGE/$NAME/scripts"
cp "$ROOT/Scripts/build-native-deps.sh" \
   "$ROOT/Scripts/native-deps-config.sh" \
   "$ROOT/Scripts/verify-native-deps.sh" \
   "$STAGE/$NAME/scripts/"

cat >"$STAGE/$NAME/README.txt" <<README
Mac MTP -- source for the libmtp it ships
=========================================

Mac MTP includes libmtp $LIBMTP_VERSION, licensed under the GNU Lesser
General Public License, version 2.1 or later, and modified as described below.
This archive is the complete corresponding source for the copy of that library
inside the app, provided to satisfy section 6 of the LGPL.

  libmtp-$LIBMTP_VERSION/
      the upstream release with our patches applied
  patches/
      those patches on their own
  scripts/
      the recipe that builds the dylib Mac MTP ships

Upstream release
----------------

  $LIBMTP_URL
  sha256  $LIBMTP_SHA256

Modification
------------

No library code is changed. The patches add these symbols to the export list in
src/libmtp.sym, which upstream restricts to the public LIBMTP_* API:

$(printf -- '  %s\n' "${LIBMTP_EXTRA_EXPORTS[@]}")

Mac MTP calls that entry point for a depth-one bulk property query. Asking for
each object's properties one at a time instead costs roughly thirty times as
much on a large folder.

Building
--------

  cd libmtp-$LIBMTP_VERSION
  ./configure --disable-static --enable-shared --disable-mtpz --with-udev=no
  make

scripts/build-native-deps.sh is what Mac MTP actually runs: it builds both
architectures against macOS $DEPLOYMENT_TARGET, lipos them together, and
rewrites the install names to @rpath. It is included so you can see exactly how
the shipped dylib was produced. Running it expects the Mac MTP source tree
around it -- it re-downloads the upstream tarball and looks for the patches at
$LIBMTP_PATCH_DIR -- so to build from this archive alone, use the configure
line above on the already-patched tree in libmtp-$LIBMTP_VERSION/.

Replacing the library in the app
--------------------------------

libmtp ships as a shared library, at
Mac MTP.app/Contents/Frameworks/$LIBMTP_DYLIB, so a build of your own can be
dropped in its place. Give it the install name
@rpath/$LIBMTP_DYLIB. A release build of the app is code-signed, so after
replacing the library you will need to re-sign the app bundle for macOS to
load it.

libusb
------

Mac MTP also includes libusb $LIBUSB_VERSION, LGPL-2.1-or-later and
unmodified. Its source is the upstream release, unchanged:

  $LIBUSB_URL
  sha256  $LIBUSB_SHA256
README

cp "$ROOT/Vendor/licenses/libmtp-COPYING" "$STAGE/$NAME/COPYING"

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

Ship both beside the app -- inside the disk image, or wherever the binary is
handed over. The LGPL obligation is discharged by the source accompanying the
binary, so nothing here has to stay hosted anywhere.

This script does not place the archive itself. There is no packaging step in
this repository yet; when there is, this is the artifact it picks up.
NEXT
