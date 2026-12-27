# mac-mtp

A native, read-only FSKit filesystem for browsing Android MTP devices in Finder on macOS 27+.

https://github.com/user-attachments/assets/d7dbf474-00a1-4634-9382-22794d045b63

## Install

1. Download `MacMTP.dmg` from [GitHub Releases](https://github.com/aditya24raj/mac-mtp/releases/latest) (macOS 27+, Apple silicon).
2. Drag **Mac MTP.app** to `/Applications`.
3. Enable **Mac MTP File System** in **System Settings → General → Login Items & Extensions → File System Extensions**.
4. Connect an unlocked Android device in **File Transfer** mode and open **Mac MTP**.

## Architecture

```text
Finder / VFS → MacMTPFSKit → MTPReadOnlyBackend → LibMTPBackend → MTPDeviceSession → libmtp/libusb → Android
```

Key design choices:
- **Direct FSKit mounts:** The host app mounts each device via `FSClient.shared.mountSingleVolume` backed by a local marker file (`FSPathURLResource`), so volumes mount under `/Volumes/<Device Name>` as local volumes in Finder's Locations without a privileged helper.
- **Ranged reads:** File reads use `LIBMTP_GetPartialObject` instead of downloading whole files first.
- **Read-only:** All mutating FSKit operations return `EROFS`.
- **Path-based identity:** Android may renumber MTP object handles mid-session, so item identity is `(storage, path)` and handles are treated as session-local lookup state.
- **Serialized USB access:** All libmtp calls run through `MTPDeviceSession` / `MTPWorkQueue` (prioritizing folder ops over queued file reads). Host discovery pauses while a device is mounted so only the FSKit extension holds the USB interface.

## Project layout

- `MacMTPApp/` — SwiftUI host app, USB hotplug/device discovery, mount control, diagnostics
- `MacMTPFSKit/` — FSKit filesystem extension (`MTPFileSystem`, `MTPVolume`, `MTPFSItem`, `MTPMountTable`)
- `MacMTPCore/MTP/` — MTP backend, folder/metadata caches, serialized USB session, tuning constants
- `Shared/` — Shared device descriptors and mount contract
- `MacMTPTests/` — Unit tests using in-memory `FakeMTPBackend`
- `Native/CLibMTP/` — C shim and modulemap for vendored libmtp
- `Vendor/` — Pinned universal `libmtp`/`libusb` dylibs, patches, and licenses
- `Scripts/` — Build, release DMG, native dependency verification, and LGPL source packaging scripts

## Build & test

Requires macOS 27+ and Xcode 27+. Vendored `libmtp`/`libusb` dylibs are checked into `Vendor/`.

```sh
# Compile check (unsigned)
xcodebuild -project MacMTP.xcodeproj -scheme MacMTP \
  -destination 'platform=macOS' -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build

# Unit tests
xcodebuild -project MacMTP.xcodeproj -scheme MacMTP \
  -destination 'platform=macOS' -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO test
```

Live mounting requires signing `MacMTP` (`com.apple.developer.fskit.mount`) and `MacMTPFSKit` (`com.apple.developer.fskit.fsmodule`) with a matching team (`Config/Signing.xcconfig`).

```sh
# Build signed release DMG + LGPL source archive in .build/dist/
./Scripts/build-release-dmg.sh [--development] [--notary-profile <profile>]

# Verify vendored native libraries
./Scripts/verify-native-deps.sh
```

## Logs

```sh
log stream --style compact --level debug --predicate 'subsystem BEGINSWITH "dev.mac-mtp."'
```

## License

GPL-3.0 ([LICENSE](LICENSE)). Vendored `libmtp` and `libusb` are LGPL-2.1+ (`Vendor/licenses/`).
