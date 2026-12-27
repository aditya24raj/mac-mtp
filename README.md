# mac-mtp

mac-mtp is a native, read-only FSKit filesystem for browsing Android MTP
devices in Finder. A small SwiftUI host discovers connected devices; the
`MacMTPFSKit` extension maps filesystem operations directly to the existing
libmtp backend. File reads use MTP partial-object requests, so opening or
seeking in a file does not first materialize the whole object into a File
Provider replica.

This branch intentionally supports macOS 26.4 and newer. The former replicated
File Provider adapter and its transfer UI have been removed. Mutating FSKit
operations return `EROFS`; the backend exposes only read operations.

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

- macOS 26.4 or newer
- Xcode 27 or newer (the macOS 27 SDK)
- An Apple Development provisioning profile containing the
  `com.apple.developer.fskit.fsmodule` entitlement for live mounts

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
   Mac** for compile-time development. A development run cannot perform a
   privileged mount by itself.
2. Build the signed installer and install it with the standard macOS Installer:

   ```sh
   ./Scripts/build-signed-helper-pkg.sh
   open .build/dist/MacMTP-with-helper.pkg
   ```

   Administrator approval is required once during installation. The package
   installs the signed app plus a constrained, signature-validated mount
   helper; mounting does not request or handle an administrator password.
3. Enable **Mac MTP File System** under **System Settings → General → Login
   Items & Extensions → File System Extensions**. Use the individual extension
   switch inside the category sheet.
4. Connect and unlock an Android device, choose **File Transfer / Android
   Auto**, and close other software that may own the MTP session.
5. Open `/Applications/Mac MTP.app`, wait for the device to become ready, and
   choose **Mount**. The device row then provides **Open Finder** and
   **Unmount** actions.

Multiple devices can remain mounted together, and connecting another phone
continues discovery without reopening mounted devices. If a volume outlives its
USB connection, the app replaces it when the phone reconnects. Each mount directory
includes the device ID, so phones with the same display name have separate paths.

The installed helper prepares the protected mount directory and a private,
read-only 1 MB carrier image containing the device selector. It attaches that
image without mounting it, then asks Disk Arbitration to mount it in the
logged-in user's extension session so Finder is notified and lists the phone
under **Locations**. On macOS versions where Disk Arbitration does not yet
probe the FSKit module, it falls back to the equivalent direct mount:

```sh
sudo install -d -o "$USER" '/Volumes/Mac MTP - Pixel (DEVICE-ID)'
hdiutil attach -nomount -readonly \
  -imagekey diskimage-class=CRawDiskImage /private/var/run/com.example.mac-mtp/mtp-DEVICE-ID.img
mount -F -t macmtp -o rdonly /dev/diskN '/Volumes/Mac MTP - Pixel (DEVICE-ID)'
```

`-F` resolves `macmtp` as an FSKit module. The extension reads the tagged
carrier header to select the specific discovered device. The carrier is needed
because the macOS 26.5 `mount` frontend always constructs a block-device FSKit
resource for its `special` argument; it doesn't construct a generic URL
resource. Its partitionless media declaration lets Disk Arbitration offer the
carrier to Mac MTP's strict header probe and publish a successful mount to
Finder. Unmount from the app, Finder, or:

```sh
umount '/Volumes/Mac MTP - Pixel (DEVICE-ID)'
```

(`diskutil unmount` is refused by StorageKit with error 119 because the
fallback `mount -F` path leaves the raw carrier classified as uninitialized.)

The helper first requests a normal unmount. If macOS reports `Resource busy`
after FSKit has retained kernel-only vnode references, it retries that read-only
volume with a forced unmount before detaching and removing the private carrier.

The package build unregisters its DerivedData copy after producing the
installer. This keeps the installed extension as the sole FSKit registration
and avoids ambiguous extension launches during updates.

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

The signed-installer script runs dependency verification, generates the source
archive, and validates its checksum and expected contents before building. It
writes these three files to `.build/dist/` (or beside a custom output `.pkg`):

- `MacMTP-with-helper.pkg`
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

The signed installer is the supported installation path. The obsolete ad-hoc
DMG builder and experimental local-carrier mounting script have been retired;
they did not install the privileged helper required by the supported workflow.
