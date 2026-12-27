# mac-mtp

A read-only Android MTP filesystem for macOS 27+ using FSKit.

```text
Finder → MacMTPFSKit → MTPBackend → LibMTPBackend → MTPDeviceSession → libmtp/libusb → Android
```

## Start here

| Area | File |
|---|---|
| FSKit resource lifecycle | `MacMTPFSKit/MTPFileSystem.swift` |
| Loaded volumes, keyed by device | `MacMTPFSKit/MTPMountTable.swift` |
| Volume operations and read-only policy | `MacMTPFSKit/MTPVolume.swift` |
| FSKit item identity table | `MacMTPFSKit/MTPFSItem.swift` |
| Read-only backend contract | `MacMTPCore/MTP/MTPReadOnlyBackend.swift` |
| Real MTP implementation | `MacMTPCore/MTP/LibMTPBackend.swift` |
| Serialized USB session | `MacMTPCore/MTP/MTPDeviceSession.swift` |
| Directory cache | `MacMTPCore/MTP/MTPFolderCache.swift` |
| Measured constants | `MacMTPCore/MTP/MTPTuning.swift` |
| Device discovery UI | `MacMTPApp/MTPDeviceDiscoveryController.swift` |

`MacMTPCore/MTP` contains the framework-independent MTP core; the File Provider
adapter itself was deleted.

## Invariants

- Identity is storage plus path, never an MTP object handle.
- A child is addressable only after its parent has been listed in this session.
- libmtp access is serialized through `MTPDeviceSession`.
- FSKit reads use `LIBMTP_GetPartialObject`; do not reintroduce whole-file
  materialization on the read path.
- This phase is read-only. Every mutation callback must return `EROFS`.
- FSKit receives complete directory enumerations. Old File Provider first-paint
  batching does not belong in this adapter.
- A folder read that never reached every object the device reported is refused,
  not served short. See `MTPListingCoverage`.
- On macOS 27, `fskitd` runs one `MacMTPFSKit` process per mounted volume (plus
  one resident probe instance), and `MTPMountTable` still keys per-device state
  by selector so multiple resources could also share one process safely.

The reasoning behind backend tuning is in `Docs/Measurements.md`.

## Build and test

```sh
xcodebuild -project MacMTP.xcodeproj -scheme MacMTP \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/dd CODE_SIGNING_ALLOWED=NO build
```

```sh
xcodebuild -project MacMTP.xcodeproj -scheme MacMTP \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/dd CODE_SIGNING_ALLOWED=NO test
```

Live mounting requires macOS 27+, provisioning profiles carrying
`com.apple.developer.fskit.mount` (app) and `com.apple.developer.fskit.fsmodule`
(extension), the extension enabled in System Settings, and an unlocked phone in
File Transfer mode. The host app runs with Hardened Runtime (unsandboxed so
`FileManager.unmountVolume` is permitted by DiskArbitration); the FSKit
extension runs in the App Sandbox.
