#!/bin/bash
#
# The facts about the vendored libusb and libmtp that both
# build-native-deps.sh and verify-native-deps.sh have to agree on. Sourced,
# never run.
#
# Change a pinned value here, then re-run ./Scripts/build-native-deps.sh and
# commit the rebuilt Vendor/. verify-native-deps.sh exists to catch the case
# where you do the first half and forget the second.

# Upstream release tarballs. The checksums are Homebrew's for the same
# versions, not ones this script computed from what it downloaded.
LIBUSB_VERSION="1.0.30"
LIBUSB_URL="https://github.com/libusb/libusb/releases/download/v${LIBUSB_VERSION}/libusb-${LIBUSB_VERSION}.tar.bz2"
LIBUSB_SHA256="fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf"

# Native/CLibMTP/shim.h refuses to run against any libmtp but this one: it
# reproduces structure layouts that are not part of the public headers. Moving
# this version means re-verifying that shim.
LIBMTP_VERSION="1.1.23"
LIBMTP_URL="https://downloads.sourceforge.net/project/libmtp/libmtp/${LIBMTP_VERSION}/libmtp-${LIBMTP_VERSION}.tar.gz"
LIBMTP_SHA256="74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed"

# Internal libmtp symbols added to its export list. See the comment at the
# libmtp build step, and Native/CLibMTP/shim.h for the caller. These are the
# modification the LGPL notice has to disclose, so verify checks that the
# shipped NOTICE.txt still names every one of them.
#
# This list is the expectation, not the mechanism: the change itself lives in
# LIBMTP_PATCH_DIR, and the build asserts afterwards that every symbol named
# here really did end up in the export list. Adding one to this array without
# writing the patch fails the build rather than silently shipping less than the
# notice claims.
LIBMTP_EXTRA_EXPORTS=(ptp_mtp_getobjectproplist_generic)

# Our modifications to libmtp, as patches applied in sorted order to the
# unpacked upstream tree. The LGPL obliges us to distribute these along with
# the binaries we build from them, so they are checked in as source rather
# than expressed as edits inside the build script -- see
# Scripts/package-lgpl-source.sh, which ships them.
LIBMTP_PATCH_DIR="Vendor/patches"
LIBUSB_PATCH_DIR="Vendor/libusb-patches"

DEPLOYMENT_TARGET="14.0"
ARCHS=(arm64 x86_64)

# The install names the app links against. Keep these in sync with
# Config/NativeDependencies.xcconfig.
LIBUSB_DYLIB="libusb-1.0.0.dylib"
LIBMTP_DYLIB="libmtp.9.dylib"
