# mac-mtp

mac-mtp is a macOS app and Replicated File Provider extension that exposes an
Android MTP device in Finder without pretending that MTP is a POSIX filesystem.
It discovers real devices through libmtp/libusb, registers one File Provider
domain per connected phone, supports reads and writes, and downloads file
contents only when Finder materializes them.

For the rationale behind measured constants and earlier performance experiments,
see [Docs/Measurements.md](Docs/Measurements.md). The original fake-device,
read-only phase brief is retained only as
[Docs/Archive/Phase1.md](Docs/Archive/Phase1.md).

For a connected Pixel, Finder shows a hierarchy such as:

```text
Pixel 6a
└── Internal shared storage
    ├── DCIM
    ├── Download
    └── …
```

`Mac MTP` is the provider brand. The phone model is the runtime domain display
name, and each MTP storage appears directly below the domain root.

## Current behavior

- USB hotplug events trigger discovery; a periodic reconciliation covers
  devices that become ready after being unlocked or switched to File Transfer.
- Connecting a ready phone adds its Finder domain. Disconnecting removes the
  domain and its local replica.
- Finder can enumerate folders, materialize files, request embedded thumbnails,
  create folders, upload files, delete items, rename or move items within one
  storage, and replace file contents.
- Device-originated object and storage events refresh folders that have already
  been browsed. A folder never browsed on this Mac is read normally when first
  opened.
- The app records active transfers because Finder's copy sheet does not expose
  File Provider materialization progress. The Transfers panel shows accurate
  upload and download progress and supports cancellation.
- `FakeMTPBackend` is a deterministic test fixture only. Production domains use
  `LibMTPBackend` and real devices.

MTP operations for a device share one serialized session. Enumeration,
metadata, and transfers take the interactive lane; previews and event polling
use the deferrable lane so a thumbnail backlog cannot block a newly opened
folder.

Large folders are handed to File Provider in stages. The canonical values live
in `MacMTPFileProvider/MTP/MTPTuning.swift`: the first enumeration returns 5
items, folders containing at most 100 items are returned whole, and the
working-set change feed delivers the remainder in batches of 100. The history
behind these values, including superseded sizes, belongs in
[Docs/Measurements.md](Docs/Measurements.md#handing-a-folder-to-finder).

## Project structure

- `MacMTPApp/` contains the SwiftUI app, device discovery, domain reconciliation,
  and transfer UI.
- `MacMTPFileProvider/` contains the replicated File Provider extension and its
  adapter layer.
- `MacMTPFileProvider/MTP/` contains the FileProvider-independent MTP model,
  backend protocol, real backend, metadata cache, event handling, USB scheduler,
  per-device session, and measured tuning constants.
- `Shared/` contains device descriptors, app-private registry persistence,
  transfer models, and domain identifiers used by the app and extension.
- `MacMTPTests/` contains the logic tests and test-only `FakeMTPBackend`.
- `Native/CLibMTP/` exposes the vendored libmtp headers and the version-pinned
  bulk-property shim to Swift.
- `Vendor/` contains the pinned universal libmtp/libusb dylibs, licenses, and
  the patch applied to libmtp.
- `Scripts/` contains dependency build, verification, notice, and LGPL source
  packaging scripts.

The primary boundary is:

```text
Finder → File Provider → MTPBackend → LibMTPBackend → MTPDeviceSession
                                                        ↓
                                                libmtp/libusb → Android

Tests  → File Provider adapter → FakeMTPBackend
```

## Identity and File Provider model

Item identifiers use the storage plus the object's path. They do not use MTP
object handles: Android responders can renumber handles and even reuse an old
handle for a different object during one connection. Handles are session-local
lookup data and are verified before content transfer or destructive writes.

Path identity means a rename or move changes the identifier. The provider
returns the new identifier through File Provider's merge behavior. Renaming a
folder consequently invalidates cached descendant identifiers; Finder removes
those stale items and enumerates the folder at its new identifier. Cross-storage
moves are refused because Android responders do not reliably implement them.

The system owns materialized local copies. Opening a dataless file calls
`fetchContents`; the extension downloads the complete MTP object into File
Provider's temporary volume and returns that URL. Creating or replacing a file
uploads a complete object. MTP cannot rewrite bytes in place, so replacement is
implemented as upload, delete, then rename, with cleanup on failure.

The extension persists a bounded metadata snapshot for synchronous File Provider
lookups and ancestor resolution, but never treats it as a current folder
listing. Snapshots contain names, sizes, and dates—not file contents or
thumbnails—and expire after 24 hours. Disconnecting a phone or quitting the app
removes its snapshot.

The working set contains storage roots plus changes for folders Finder is
actively filling or refreshing. Publishing an entire previously browsed tree
would make `fileproviderd` ingest thousands of records before serving an
interactive request.

## Prerequisites and signing

- macOS 15 or newer
- Xcode 16 or newer (currently tested with Xcode 26.6)
- An Apple Development team and certificate for normal Xcode signing; the
  ad-hoc DMG workflow below does not require one

No Homebrew installation or runtime network access is required. Universal
libmtp and libusb dylibs are checked into `Vendor/` and linked through
`Config/NativeDependencies.xcconfig`.

Select the same team for the `MacMTP` and `MacMTPFileProvider` targets, or set:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_ID_PREFIX = com.yourcompany
```

The device descriptor needed to open a phone is persisted by File Provider in
the domain's `userInfo`, and the provider keeps its metadata cache in its own
sandbox. Transfer progress uses File Provider's brokered service channel and an
anonymous XPC endpoint. The app's discovery cache lives in its private
Application Support container. No App Group or shared container is required.

### Vendored native dependencies

`Scripts/verify-native-deps.sh` verifies architectures, deployment targets,
install names, dependency paths, versions, checksums, and signatures without
rebuilding or using the network.

`Scripts/build-native-deps.sh` is the supported regeneration path. It downloads
the pinned upstream archives, verifies them, applies `Vendor/patches/`, builds
both architectures, rewrites install names, signs the results, regenerates the
notice, and runs verification before replacing `Vendor/` artifacts.

The vendored libmtp is modified to export the bulk-property function used by
`Native/CLibMTP/shim.h`. `Scripts/package-lgpl-source.sh` creates the
reproducible corresponding-source archive and checksum that must accompany a
distributed binary. `Scripts/build-adhoc-dmg.sh` includes both artifacts when
it packages a development build in a disk image.

## Build and run

1. Open `MacMTP.xcodeproj` in Xcode.
2. Resolve signing for both targets with the same team, or use the ad-hoc DMG
   workflow below.
3. Connect and unlock an Android phone, select **File Transfer / Android Auto**,
   and close any other application that may own the MTP session.
4. Run the shared `MacMTP` scheme on **My Mac**.
5. Wait for **Available in Finder**. If prompted, enable **Mac MTP** under
   **System Settings → General → Login Items & Extensions → File Providers**.
6. Open **Mac MTP - <phone>** in Finder and browse a storage.

The app window may be closed while monitoring continues. Explicitly quitting
the app stops USB monitoring and removes its domains. On its first launch, Mac
MTP registers itself to start at login so device detection remains available.
A login launch starts monitoring without creating a window or Dock icon. The
user can disable or re-enable automatic startup under **System Settings →
General → Login Items**; the app never overrides a later change made there.
Explicitly opening Mac MTP switches it into a normal Dock application and
creates the main window. Closing its last ordinary window returns the running
app to background mode and removes its Dock icon without stopping monitoring;
Command-Q remains the explicit stop-and-clean-up action.

Command-line build:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project MacMTP.xcodeproj \
  -scheme MacMTP \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$PWD/.build/DerivedData" \
  build
```

Run tests by replacing `build` with `test`. Adding
`CODE_SIGNING_ALLOWED=NO` provides a compile-only check; an unsigned build
cannot register a working Finder provider.

### Ad-hoc DMG

For a development build that can be copied to another Mac without an Apple
Development certificate, run:

```sh
./Scripts/build-adhoc-dmg.sh
```

The script builds both architectures, signs the native libraries, File Provider
extension, and containing app ad hoc, verifies the result, and writes a compact
drag-to-install disk image to `.build/dist/MacMTP-adhoc.dmg`. Its **Open Source**
folder contains the required LGPL source archive and checksum. The source
packaging step needs network access the first time. An ad-hoc build is neither
Developer ID signed nor notarized: each destination Mac must approve it in
Privacy & Security and enable Mac MTP under Login Items & Extensions -> File
Providers.

The C shim also has a device-free AddressSanitizer harness:

```sh
clang -fsanitize=address -g -O1 -Wall \
  -INative/CLibMTP -IVendor/include -IVendor/include/libusb-1.0 \
  Native/CLibMTP/Tests/shim_harness.c -o /tmp/shim_harness
/tmp/shim_harness
```

`Native/CLibMTP/Tests/event_harness.c` requires a real device and a real libmtp
session. Quit Mac MTP first, then build and run it to inspect the event stream:

```sh
clang -g -O1 -Wall \
  -IVendor/include -IVendor/include/libusb-1.0 \
  Native/CLibMTP/Tests/event_harness.c \
  -LVendor/lib -lmtp -lusb-1.0 -Wl,-rpath,"$PWD/Vendor/lib" \
  -o /tmp/event_harness
/tmp/event_harness --folder DCIM/Camera --seconds 120
```

## Reset or remove domains

Use the app instead of deleting anything under `~/Library/CloudStorage`:

- **Reset Finder** discards and recreates one phone's local replica.
- Unplugging a phone removes its domain; reconnecting recreates the same stable
  domain identity.
- Quitting the app removes every domain it owns.
- Launching the app removes legacy and stale fixture domains.
- To uninstall, quit the app before deleting it.

## Logs and diagnostics

Two processes, two subsystems. The app — USB hotplug, discovery, domain
registration and removal, transfers — logs under `dev.mac-mtp.app`. The
extension — initialization, enumeration, lookup, transfer, thumbnails, and
device events — logs under `dev.mac-mtp.provider`. They are separate so that
streaming one does not pull in the other; the prefix is shared so that one
predicate can ask for both.

```sh
/usr/bin/log stream --style compact --level debug \
  --predicate 'subsystem BEGINSWITH "dev.mac-mtp."'
```

Nothing is written to disk. A log line exists only in the system log store on
the machine that produced it, which is a size-capped ring shared with every
other process on the Mac — so collect after reproducing, not later.

Choose **Collect Diagnostics…** from the app menu, or **Report a Problem** in
the main window, to open the Diagnostics window. Its copy button puts a `log
show` form of that same predicate on the clipboard, redirected to a file on the
Desktop that a bug report can attach. There is no in-app export: under the App
Sandbox `OSLogStore.local()` is privilege-gated, and a `log show` the app spawns
inherits the sandbox and is denied the log store. The user's own Terminal has
neither restriction, so the app hands over the predicate instead of reading the
logs itself. The exported file lists file and folder names from the phone.

For a signed local build, these are also useful:

```sh
pluginkit -m -A -D -p com.apple.fileprovider-nonui
fileproviderctl dump
```

## Known limits

- A change in a folder never browsed on this Mac is not proactively reported;
  its first enumeration reads the device normally.
- MTP has no trash or undo. Deletes are immediate, and non-empty folders are
  removed recursively only when File Provider requests recursive deletion.
- Cross-storage moves are unsupported.
- A blocking libmtp call cannot be preempted. Cancellation is observed through
  libmtp's progress callback during transfers; an already-running metadata call
  must finish.
- Finder's copy sheet remains at “Preparing to copy” while File Provider
  materializes a download. The app's Transfers panel is the accurate progress
  surface.
- Changing the identifier format invalidates Finder's stored identifiers and
  requires **Reset Finder**.
- The provider relies on a patched, version-pinned libmtp layout for bulk
  metadata. Validation failure falls back to slower per-object reads.

Implementation trade-offs, hardware observations, superseded tuning values,
and benchmark tables are maintained in
[Docs/Measurements.md](Docs/Measurements.md).
