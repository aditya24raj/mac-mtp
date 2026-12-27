# mac-mtp

mac-mtp is a native, read-only FSKit filesystem for browsing Android MTP
devices in Finder. A small SwiftUI host discovers connected devices; the
`MacMTPFSKit` extension maps filesystem operations directly to the existing
libmtp backend. File reads use MTP partial-object requests, so opening or
seeking in a file does not first materialize the whole object into a File
Provider replica.

This branch intentionally supports macOS 27 and newer. The former replicated
File Provider adapter, privileged mount helper, and carrier disk image have been
removed. Mutating FSKit operations return `EROFS`; the backend exposes only read
operations.

## Download

Grab the signed and notarized **`MacMTP.dmg`** from
[GitHub Releases](https://github.com/aditya24raj/mac-mtp/releases/latest)
(requires macOS 27 or newer on Apple silicon). Drag **Mac MTP.app** to
`/Applications`, then enable **Mac MTP File System** under **System Settings →
General → Login Items & Extensions → File System Extensions**.

## Architecture

```text
Finder / VFS
    ↓
FSKit (`MacMTPFSKit`)
    ↓
MTPBackend → LibMTPBackend → MTPDeviceSession
                                   ↓
                           libmtp/libusb → Android
```

The app and Finder volume prefer the phone's MTP friendly name when provided,
falling back to its model, manufacturer, and finally “MTP device”. Names do not
change the stable device identity.

Each mounted device exposes its MTP storage roots at the filesystem root. MTP
items keep path-based identities because Android responders may renumber or
reuse object handles during a connection. Handles are session-local lookup
data, verified before a read and rechecked at least every second while a file
is being read.

The extension implements activation, lookup, complete directory enumeration,
attributes, open/close, and ranged reads. It reports read-only mount options
and rejects create, write, remove, rename, linking, and attribute mutation.
Directory metadata is cached in memory without file contents; stale listings
are refreshed before FSKit returns them.

## Requirements

- macOS 27.0 or newer
- Xcode 27 or newer (the macOS 27 SDK)
- An Apple Development or Developer ID provisioning profile carrying
  `com.apple.developer.fskit.mount` (on `MacMTP`) and
  `com.apple.developer.fskit.fsmodule` (on `MacMTPFSKit`) for live mounts

The universal libmtp and libusb dylibs are checked into `Vendor/`; no Homebrew
installation or runtime network access is required.

Set the same signing team for the `MacMTP` and `MacMTPFSKit` targets, or set:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_ID_PREFIX = com.yourcompany
```

An unsigned build is useful for compile checks but cannot register a working
filesystem module. Ad-hoc signing makes a structurally valid app, but macOS
does not enable an FSKit module carrying this entitlement without suitable
provisioning.

## Build and mount

1. Open `MacMTP.xcodeproj`, select the `MacMTP` scheme, and run it on **My
   Mac** for development, or build the signed drag-to-Applications disk image:

   ```sh
   ./Scripts/build-release-dmg.sh
   open .build/dist/MacMTP.dmg
   ```

   By default, the script archives and exports a **Developer ID**–signed build
   with hardened runtime and secure timestamps (pass `--development` for local
   Apple Development signing). To notarize and staple both `Mac MTP.app` and
   `MacMTP.dmg`, store a `notarytool` keychain profile once and pass
   `--notary-profile <profile>` (or set `MACMTP_NOTARY_PROFILE`):

   ```sh
   xcrun notarytool store-credentials macmtp-notary \
     --apple-id you@example.com --team-id YOUR_TEAM_ID
   ./Scripts/build-release-dmg.sh --notary-profile macmtp-notary
   ```

   Copy **Mac MTP.app** to `/Applications`. No administrator password, launch
   daemon, or privileged helper is required.
2. Enable **Mac MTP File System** under **System Settings → General → Login
   Items & Extensions → File System Extensions** (or use **Open System
   Settings** inside the app).
3. Connect and unlock an Android device, choose **File Transfer / Android
   Auto**, and close other software that may own the MTP session.
4. Open `/Applications/Mac MTP.app`, wait for the device to become ready, and
   choose **Mount** (new devices also auto-mount once enabled). The device row
   then provides **Open Finder** and **Eject** actions.

Multiple devices can remain mounted together, and connecting another phone
continues discovery without reopening mounted devices. If a volume outlives its
USB connection, the app replaces it when the phone reconnects.

The app mounts each phone directly through macOS 27's
`FSClient.shared.mountSingleVolume` using a per-device `FSPathURLResource`
marker file in the user's cache directory. Because the resource is a local file
path, macOS mounts the volume under `/Volumes/<Device Name>` with `MNT_LOCAL`
(`DAVolumeNetwork = 0`), so Finder displays it under **Locations** and on the
Desktop with the bundled standalone phone `.VolumeIcon.icns` (served via
read-only `FSVolume.XattrOperations` for `com.apple.FinderInfo` on the volume
root).

Unmount from the app, Finder, or:

```sh
diskutil unmount '/Volumes/Pixel 6a'
```

The release script unregisters its DerivedData copy after producing the disk
image so `/Applications/Mac MTP.app` remains the sole FSKit registration.

Command-line compile check:

```sh
xcodebuild -project MacMTP.xcodeproj \
  -scheme MacMTP \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$PWD/.build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Run the logic tests by replacing `build` with `test`.

## Project layout

- `MacMTPFSKit/` contains the FSKit lifecycle, volume, and item adapters.
- `MacMTPCore/MTP/` contains the framework-independent MTP model,
  cache, serialized device session, and libmtp backend.
- `MacMTPApp/` contains device discovery, the host UI, login-item handling, and
  diagnostics.
- `Shared/` contains the mount/XPC contract, device descriptors, and app-private
  discovery persistence.
- `MacMTPTests/` contains backend and cache logic tests using the deterministic
  in-memory `FakeMTPBackend`.
- `Native/CLibMTP/` exposes vendored libmtp APIs and the bulk-property shim.
- `Vendor/` contains pinned native libraries, licenses, and libmtp patches.

`Scripts/verify-native-deps.sh` validates the vendored libraries without
network access. `Scripts/build-native-deps.sh` regenerates them from pinned
upstream sources, and `Scripts/package-lgpl-source.sh` builds the corresponding
LGPL source archive.

The release script runs dependency verification, generates the source archive,
and validates its checksum and expected contents before building. It writes
these three files to `.build/dist/` (or beside a custom output `.dmg`):

- `MacMTP.dmg`
- `libmtp-1.1.23-macmtp-src.tar.gz`
- `libmtp-1.1.23-macmtp-src.tar.gz.sha256`

Distribute all three together. Users can find the archive name and retrieval
instructions under **Mac MTP → Acknowledgements… → Notice**. The source archive
contains the native libraries, patches, and rebuild instructions; it is not
installed into Applications and does not contain the Mac MTP application source.
The first source-packaging run needs network access unless the pinned upstream
tarballs are already cached.

To check an existing set of release source files without rebuilding:

```sh
./Scripts/verify-native-deps.sh --release-dir .build/dist
```

## Diagnostics

The app logs under `dev.mac-mtp.app`; the filesystem extension logs under
`dev.mac-mtp.fskit`.

```sh
/usr/bin/log stream --style compact --level debug \
  --predicate 'subsystem BEGINSWITH "dev.mac-mtp."'
```

The app's **Collect Diagnostics…** window provides a copyable command that
exports recent matching log entries to the Desktop.

While a volume is mounting or mounted, host-app MTP discovery is suspended so
only the FSKit extension owns the phone's USB interface. The extension watches
physical USB presence independently; cable removal invalidates the volume,
cancels queued reads, and makes later callbacks fail with `ENXIO` rather than
continuing to use a stale libmtp session.

The vendored libmtp does not reset USB on macOS when closing a session or
recovering from an open-session I/O failure. Those resets re-enumerate Android
phones and can feed a discovery/automatic-mount loop. Instead, opening returns
an error and releases its handle. A phone whose MTP responder is stuck may need
an explicit cable reconnect. Logs under `dev.mac-mtp.native` distinguish
`reason=close-session` from `reason=open-session-io` when a reset is suppressed.
The libusb Darwin control-transfer path also rejects a missing device interface
with `LIBUSB_ERROR_NO_DEVICE` instead of dereferencing it.

Run deterministic native recovery regressions (after the build has cached the
pinned tarballs) with:

```sh
python3 Scripts/test-native-usb-recovery.py
```

These execute the patched C recovery functions with injected transport failures
and AddressSanitizer/UndefinedBehaviorSanitizer. Live verification still requires
each phone: discover, mount, browse, unmount, reconnect, and check that hotplug
events settle instead of triggering a continuous scan/mount cycle.

The rationale and measurements behind backend constants remain in
[`Docs/Measurements.md`](Docs/Measurements.md). The old File Provider phase
brief is retained only as historical context in
[`Docs/Archive/Phase1.md`](Docs/Archive/Phase1.md).

## License

Mac MTP is licensed under the [GNU General Public License v3.0](LICENSE).
Vendored `libmtp` and `libusb` shared libraries are licensed under the GNU
Lesser General Public License v2.1 or later (see `Vendor/licenses/`).
