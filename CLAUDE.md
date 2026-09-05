# mac-mtp

A read-only Android MTP filesystem for macOS 26.4+ using FSKit.

```text
Finder → MacMTPFSKit → MTPBackend → LibMTPBackend → MTPDeviceSession → libmtp/libusb → Android
```

## Start here

| Area | File |
|---|---|
| FSKit resource lifecycle | `MacMTPFSKit/MTPFileSystem.swift` |
| Volume operations and read-only policy | `MacMTPFSKit/MTPVolume.swift` |
| FSKit item identity table | `MacMTPFSKit/MTPFSItem.swift` |
| Backend contract | `MacMTPFileProvider/MTP/MTPBackend.swift` |
| Real MTP implementation | `MacMTPFileProvider/MTP/LibMTPBackend.swift` |
| Serialized USB session | `MacMTPFileProvider/MTP/MTPDeviceSession.swift` |
| Directory cache | `MacMTPFileProvider/MTP/MTPFolderCache.swift` |
| Measured constants | `MacMTPFileProvider/MTP/MTPTuning.swift` |
| Device discovery UI | `MacMTPApp/MTPDeviceDiscoveryController.swift` |

`MacMTPFileProvider/MTP` is a historical directory name. Its contents are the
framework-independent MTP core; the File Provider adapter itself was deleted.

## Invariants

- Identity is storage plus path, never an MTP object handle.
- A child is addressable only after its parent has been listed in this session.
- libmtp access is serialized through `MTPDeviceSession`.
- FSKit reads use `LIBMTP_GetPartialObject`; do not reintroduce whole-file
  materialization on the read path.
- This phase is read-only. Every mutation callback must return `EROFS`.
- FSKit receives complete directory enumerations. Old File Provider first-paint
  batching does not belong in this adapter.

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

Live mounting needs an Apple Development profile containing the FSKit module
entitlement, the extension enabled in System Settings, and an unlocked phone in
File Transfer mode.
