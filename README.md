# mac-mtp File Provider proof of concept

This repository contains a macOS app and a **Replicated File Provider** extension. It proves that an Android MTP hierarchy can appear in Finder without pretending that MTP is a POSIX filesystem. Phase 2C detects real devices with libmtp/libusb, creates one stable File Provider domain per connected phone, enumerates real folders, and downloads requested files on demand.

The app scans USB every three seconds and reports each detected Android device's manufacturer, model, serial number, USB IDs, and MTP storage metadata. Ready devices are persisted in the shared App Group and synchronized with Finder: connecting a phone adds its domain and disconnecting it removes that domain within the next scan cycle. When the extension owns the MTP interface, a lightweight libusb presence check prevents that expected exclusivity from being mistaken for a physical disconnect.

For a connected Pixel, Finder should show the phone's real hierarchy, for example:

```text
Pixel 6a                           dynamic domain display name
└── Internal shared storage        MTP storage:00010001
    ├── DCIM
    ├── Download
    └── …                           real MTP objects
```

`mac-mtp` is the static app/provider brand. The phone model is the runtime `NSFileProviderDomain` display name. Each device enumerates its MTP storages directly under its synthetic domain root. MTP storage/object identifiers may repeat across devices because File Provider scopes item identifiers to their domain. Two fake device domains remain available from the app as deterministic development fixtures.

## Project structure

- `Native/CLibMTP` exposes Homebrew's libmtp C headers to Swift through a small Clang module.
- `MacMTPApp/LibMTPDeviceDiscovery.swift` performs serialized, off-main-thread device discovery and copies all C-owned metadata into immutable Swift values before closing the MTP session.
- `Shared/MTPDeviceDescriptor.swift` models real device/storage discovery output and derives a deterministic, privacy-preserving identity from the serial number, with USB location as the fallback.
- `Shared/MTPDeviceRegistry.swift` stores ready-device descriptors and browse metadata locations in the shared App Group so the separately launched extension can resolve a domain back to its USB device.
- `Shared/FakeDeviceDescriptor.swift` models discovery output: stable device identity, user-visible name, and fixture selection. The app, extension, and tests compile this same Foundation-only source.
- `MacMTP` is the SwiftUI containing app. It synchronizes ready real devices automatically and provides Connect/Disconnect actions for the optional fake fixtures.
- `MacMTPFileProvider` is the embedded `com.apple.fileprovider-nonui` app extension. macOS creates a separate extension instance for each domain; the instance selects the matching device backend from `domain.identifier`.
- `MacMTPFileProvider/MTP` is independent of FileProvider. It contains `MTPItemID`, `MTPItem`, the async `MTPBackend` protocol, the immutable `FakeMTPBackend`, and the read-only `LibMTPBackend`.
- `MacMTPTests` compiles the backend and File Provider adapter sources into a small logic-test bundle. This keeps the proof of concept free of an extra framework while testing stable MTP identities, materialized bytes, metadata mapping, repeated enumeration, and the complete working set.

The intended replacement boundary is:

```text
Finder → File Provider extension → MTPBackend → LibMTPBackend → libmtp/libusb → Android
                                             ↘ FakeMTPBackend (fixtures)
```

The real backend uses MTP storage and object IDs rather than paths as identity. It maintains a durable metadata snapshot for synchronous File Provider lookups, serializes USB operations through a persistent per-domain session, enumerates only the requested folder, and downloads a file into File Provider's temporary volume when Finder materializes it. New sessions enumerate the storage root before a nested request to accommodate Android responders that reject a nested `GetObjectHandles` as the first operation.

## Why this matches current File Provider behavior

Apple's replicated provider architecture has the system store and manage local replicas. Opening a dataless file calls `fetchContents`; this extension writes the complete fake object into `NSFileProviderManager.temporaryDirectoryURL()` and hands that URL to the system. Opening a folder calls its enumerator, which returns only the folder's immediate MTP children.

Each domain's extension instance resolves the saved device descriptor from the App Group whenever macOS launches it. The working-set enumerator returns the durable metadata already learned by browsing instead of recursively scanning a phone that may contain tens of thousands of objects.

One lifecycle-driven adjustment to the backend API is a synchronous `cachedItem(for:)` metadata lookup. File Provider requires `enumerator(for:request:)` itself to return quickly and synchronously, including rejecting stale identifiers. The libmtp backend serves that lookup from its durable snapshot and never blocks this callback on USB.

Create, modify, and delete callbacks are mandatory parts of `NSFileProviderReplicatedExtension`, even for this read-only phase. They are present, but create/modify return File Provider's terminal `cannotSynchronize` error and delete returns File Provider's rejected-deletion error. Items advertise only read/enumerate capability, and trash support is disabled on the domain.

Useful Apple references:

- [Replicated File Provider extension](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension)
- [Apple's File Provider sample](https://developer.apple.com/documentation/FileProvider/synchronizing-files-using-file-provider-extensions)
- [Synchronization, dataless items, and working sets](https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension)
- [File Provider temporary materialization directory](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/temporarydirectoryurl%28%29)
- [Finder sidebar icon configuration](https://developer.apple.com/documentation/fileprovider/setting-the-finder-sidebar-icon)

## Prerequisites and signing

- macOS 14 or newer
- Xcode 16 or newer (the project is tested with Xcode 26.6), not only Command Line Tools
- An Apple Development team/certificate able to provision an App Group
- Homebrew `libmtp` and `libusb` for the current native discovery and File Provider backend:

```sh
brew install libmtp libusb
```

`Config/NativeDependencies.xcconfig` defaults to Apple Silicon Homebrew at `/opt/homebrew`. Override `HOMEBREW_PREFIX` as a build setting if Homebrew is installed elsewhere. The current Homebrew static libraries are a local-development dependency: before distributing the app, build universal libraries with the project's macOS deployment target and complete the LGPL notices/relinking compliance work.

Select the same team for the `MacMTP` and `MacMTPFileProvider` targets in Signing & Capabilities. Alternatively, set the values in `Config/Signing.xcconfig`:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_ID_PREFIX = com.yourcompany
MTP_APP_GROUP = group.$(PRODUCT_BUNDLE_ID_PREFIX).mac-mtp
```

Use a bundle prefix and App Group unique to your team. Both the app and `.appex` consume the same `MTP_APP_GROUP`; the extension also uses it as `NSExtensionFileProviderDocumentGroup`. `REGISTER_APP_GROUPS = YES` is already enabled in the shared build settings so Xcode automatic signing can register the group and obtain matching profiles; you can instead create the App Group in the developer portal first.

There is no File Provider-specific production entitlement, iCloud entitlement, network entitlement, or File Provider testing-mode entitlement in this prototype.

## Build and run

1. Open `MacMTP.xcodeproj` in Xcode.
2. Confirm that the `MacMTP` and `MacMTPFileProvider` targets show no signing errors. Select the same development team for both if needed.
3. Connect and unlock an Android phone, then choose **File Transfer / Android Auto** in its USB preferences. Close Android File Transfer or any other application that may already own the MTP session.
4. Select the shared `MacMTP` scheme and **My Mac**, then press Run.
5. Under **Connected Android devices**, wait for **Available in Finder**. If macOS asks you to enable the extension, open **System Settings → General → Login Items & Extensions → File Providers**, enable **mac-mtp**, and return to the app.
6. In Finder, select the Location named after the phone. Expand its storage and folders; opening a file should download it from the phone and launch its normal macOS application.
7. Unplug the phone and confirm its app row and Finder domain disappear within a few seconds. Reconnect it and confirm the same stable device returns.
8. The `Pixel` and `Samsung Galaxy S24` fake domains can still be connected from **Development File Provider fixtures** when deterministic test data is useful.

The containing app does not need to stay open after registration; macOS launches the extension process when Finder needs it.

The active command-line developer directory on some machines may still point at Command Line Tools. Either switch it globally with Xcode's Locations settings or prefix commands as below:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project MacMTP.xcodeproj \
  -scheme MacMTP \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$PWD/.build/DerivedData" \
  build
```

An unsigned compile-only check is useful in CI, but an unsigned build cannot register a working Finder provider:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project MacMTP.xcodeproj \
  -scheme MacMTP \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$PWD/.build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO \
  build
```

Run the backend tests with Product → Test in Xcode or:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project MacMTP.xcodeproj \
  -scheme MacMTP \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$PWD/.build/DerivedData" \
  test
```

## Remove or reset development domains

Use the containing app rather than deleting anything under `~/Library/CloudStorage`:

- A device-row **Disconnect** removes only that device's domain; **Connect** re-adds the same stable identifier.
- **Remove All** removes only the legacy domain and the two fake fixture domains. Real domains continue to track physically connected devices.
- **Reset All** removes those managed domains with `.removeAll` and recreates both fake devices. Use it after changing fake identifiers, metadata, versions, or hierarchy.
- The app currently reconnects both fixtures when launched; they can be disconnected independently after real-device testing.
- To uninstall the prototype, click **Remove All** first, stop the app, and then delete the built app.

The code intentionally never calls `removeAllDomains`; it filters by its managed identifier prefix so future unrelated domains are preserved.

## Logs and diagnostics

Domain registration/removal is logged with category `FileProviderDomain`. Extension initialization, enumeration, lookup, and content fetch use subsystem `dev.macmtp.prototype`.

Use Xcode's debug console or stream the unified log:

```sh
log stream --style compact --level debug \
  --predicate 'subsystem == "dev.macmtp.prototype" OR category == "FileProviderDomain"'
```

For a signed local build, these commands are also useful:

```sh
pluginkit -m -A -D -p com.apple.fileprovider-nonui
fileproviderctl dump
```

## Deliberate Phase 2C limits

The implementation is read-only. There is no upload, create, edit, rename, move, delete, trash, thumbnail generation, or background MTP change feed. The metadata snapshot grows as folders are browsed; Phase 2C does not recursively index the whole phone. Disconnecting a phone removes its domain and local File Provider replica, while reconnecting recreates the same stable domain identity.

Discovery currently polls rather than using a native hot-plug callback. libmtp transfers are serialized inside each extension process, but cancellation cannot yet interrupt an in-progress C transfer. Before distribution, replace the local Homebrew archives with universal dependencies built for the supported deployment target and complete dependency licensing/notice work.
