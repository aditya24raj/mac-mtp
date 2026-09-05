# mac-mtp

mac-mtp is a native, read-only browser for Android MTP devices, built into the
app itself. One window lists connected devices in a sidebar and, beside it,
the selected device's files and folders, read directly from the libmtp
backend — no Finder mount, no system
extension. File reads use MTP partial-object requests, so opening a file does
not first materialize the whole object.

This branch intentionally supports macOS 26.4 and newer. The app has, in
order, shed a replicated File Provider adapter, an FSKit volume that mounted
the device in Finder, and their transfer/mount UI — each removed in favor of
the next simpler mechanism. The backend's write primitives (create, delete,
move, replace) remain available for a later writable phase; the browser itself
only reads for now.

## Architecture

```text
FileBrowserView (SwiftUI)
    ↓
FileBrowserSession
    ↓
MTPBackend → LibMTPBackend → MTPDeviceSession
                                   ↓
                           libmtp/libusb → Android
```

A `FileBrowserSession` is the only thing in the process allowed to hold an
open `MTPDeviceSession`/`LibMTPBackend` pair at a time; background device
discovery stands down while one is open. MTP items keep path-based identities
because Android responders may renumber or reuse object handles during a
connection — handles are session-local lookup data, verified before reads.

## Requirements

- macOS 26.4 or newer
- Xcode 26.4 or newer

The universal libmtp and libusb dylibs are checked into `Vendor/`; no Homebrew
installation or runtime network access is required.

Set your own signing team, or set:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_ID_PREFIX = com.yourcompany
```

An unsigned build is useful for compile checks. Running the app locally, even
ad-hoc signed, works without any special provisioning — unlike the FSKit
mount this app used to require, browsing a device needs no entitlement beyond
ordinary USB device access.

## Build and run

1. Open `MacMTP.xcodeproj`, select the `MacMTP` scheme, and run it on **My
   Mac**.
2. Connect and unlock an Android device, choose **File Transfer / Android
   Auto**, and close other software that may own the MTP session.
3. In the app, select the device in the sidebar once it shows as ready; its
   files appear beside it.

To build a distributable ad-hoc DMG instead:

```sh
./Scripts/build-adhoc-dmg.sh
```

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

- `MacMTPApp/` contains device discovery, the browser session and the window
  that hosts it (`ContentView.swift` is the sidebar/detail split),
  login-item handling, and diagnostics. `FileBrowserSession.swift` holds
  navigation/thumbnail/download logic testable against `FakeMTPBackend`;
  `FileBrowserSession+Live.swift` is the only place that connects it to a real
  device, kept separate so the rest doesn't need libmtp to compile.
- `MacMTPFileProvider/MTP/` contains the framework-independent MTP model,
  cache, scheduler, device session, and libmtp backend. The directory name is
  historical; no File Provider adapter remains.
- `Shared/` contains device descriptors and app-private discovery persistence.
- `MacMTPTests/` contains backend, cache, and browser-session logic tests
  using the deterministic in-memory `FakeMTPBackend`.
- `Native/CLibMTP/` exposes vendored libmtp APIs and the bulk-property shim.
- `Vendor/` contains pinned native libraries, licenses, and libmtp patches.

`Scripts/verify-native-deps.sh` validates the vendored libraries without
network access. `Scripts/build-native-deps.sh` regenerates them from pinned
upstream sources, and `Scripts/package-lgpl-source.sh` builds the corresponding
LGPL source archive.

## Diagnostics

The app logs under `dev.mac-mtp.app`; the MTP core logs under `dev.mac-mtp.core`.

```sh
/usr/bin/log stream --style compact --level debug \
  --predicate 'subsystem BEGINSWITH "dev.mac-mtp."'
```

The app's **Collect Diagnostics…** window provides a copyable command that
exports recent matching log entries to the Desktop.

While a browser session is open, background MTP discovery is suspended so only
that session owns the phone's USB interface; selecting another device, closing
the window, or unplugging the device hands discovery back.

The rationale and measurements behind backend constants remain in
[`Docs/Measurements.md`](Docs/Measurements.md). The old File Provider phase
brief is retained only as historical context in
[`Docs/Archive/Phase1.md`](Docs/Archive/Phase1.md).
