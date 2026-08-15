# mac-mtp File Provider proof of concept

This repository contains a minimal macOS app and a **Replicated File Provider** extension. It proves that an MTP-shaped object hierarchy can appear in Finder without treating MTP as a POSIX filesystem and without running a cloud server.

The experiment registers two independent device domains. Finder should show:

```text
Pixel                              dynamic domain display name
└── Internal Storage               storage:00010001
    ├── DCIM/Camera
    │   ├── IMG_0001.jpg
    │   └── IMG_0002.jpg
    └── Download/hello.txt

Samsung Galaxy S24                 dynamic domain display name
└── Internal Storage               storage:00010001
    ├── DCIM/Camera
    │   ├── IMG_0001.jpg
    │   └── IMG_0002.jpg
    └── Download/hello.txt
```

`mac-mtp` is the static app/provider brand. `Pixel` and `Samsung Galaxy S24` are runtime `NSFileProviderDomain` display names. Each device enumerates `Internal Storage` directly under its synthetic domain root. MTP storage/object identifiers may repeat across devices because File Provider scopes item identifiers to their domain.

## Project structure

- `Shared/FakeDeviceDescriptor.swift` models discovery output: stable device identity, user-visible name, and fixture selection. The app, extension, and tests compile this same Foundation-only source.
- `MacMTP` is the SwiftUI containing app. It synchronizes two simulated connected devices with two stable domains and provides per-device Connect/Disconnect plus Connect All, Remove All, and Reset All actions.
- `MacMTPFileProvider` is the embedded `com.apple.fileprovider-nonui` app extension. macOS creates a separate extension instance for each domain; the instance selects the matching device backend from `domain.identifier`.
- `MacMTPFileProvider/MTP` is independent of FileProvider. It contains `MTPItemID`, `MTPItem`, the async `MTPBackend` protocol, and the immutable `FakeMTPBackend`.
- `MacMTPTests` compiles the backend and File Provider adapter sources into a small logic-test bundle. This keeps the proof of concept free of an extra framework while testing stable MTP identities, materialized bytes, metadata mapping, repeated enumeration, and the complete working set.

The intended replacement boundary is:

```text
Finder → File Provider extension → MTPBackend → FakeMTPBackend
                                             ↘ future LibMTPBackend
```

Each fake backend generates its own valid JPEG bytes and device-specific text file on demand. It never uses paths as identity. Repeated enumeration returns the same identifiers and versions, so File Provider updates its replica instead of creating duplicates.

## Why this matches current File Provider behavior

Apple's replicated provider architecture has the system store and manage local replicas. Opening a dataless file calls `fetchContents`; this extension writes the complete fake object into `NSFileProviderManager.temporaryDirectoryURL()` and hands that URL to the system. Opening a folder calls its enumerator, which returns only the folder's immediate MTP children.

A static fake backend does not need a network service. Each domain's extension instance reconstructs the matching immutable device tree whenever macOS launches it. The working-set enumerator returns that domain's complete small tree with real parent identifiers and a stable sync anchor.

One lifecycle-driven adjustment to the proposed backend API is a synchronous `cachedItem(for:)` metadata lookup. File Provider requires `enumerator(for:request:)` itself to return quickly and synchronously, including rejecting stale identifiers. The fake backend serves that lookup from its immutable snapshot; a future libmtp backend should maintain the same kind of local metadata index and must not block this callback on USB.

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
3. Select the shared `MacMTP` scheme and **My Mac**, then press Run.
4. On first launch, the app removes the legacy `com.macmtp.pixel` prototype domain and registers `Pixel` and `Samsung Galaxy S24` using stable `dev.mac-mtp.device.…` identifiers.
5. If macOS asks you to enable the extension—or the devices are absent—open **System Settings → General → Login Items & Extensions → File Providers**, enable **mac-mtp**, return to the app, and click **Reset All**.
6. In Finder, verify that both devices appear as separate Locations. Open each device's `Download/hello.txt`; the contents identify the device. Open a JPEG under each device's `DCIM/Camera` to verify independent materialization.
7. Use the per-device **Disconnect** and **Connect** buttons and confirm that only the selected domain disappears and returns.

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
- **Remove All** removes only the legacy domain and domains under the `dev.mac-mtp.device.` prefix.
- **Reset All** removes those managed domains with `.removeAll` and recreates both fake devices. Use it after changing fake identifiers, metadata, versions, or hierarchy.
- The app reconnects both fixtures when launched because they simulate currently attached USB devices.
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

## Deliberate Phase 2A limits

There is still no libmtp or USB monitoring: both devices are deterministic fixtures. There is also no upload, create, edit, rename, move, delete, trash, remote-change feed, background sync, or custom cache. This phase proves dynamic device identity → independent File Provider domains → independent read-only MTP-shaped backends.
