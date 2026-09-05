# mac-mtp

A read-only Android MTP file browser for macOS, built into the app itself
rather than mounted as a Finder volume.

```text
FileBrowserView → FileBrowserSession → MTPBackend → LibMTPBackend → MTPDeviceSession → libmtp/libusb → Android
```

## Start here

| Area | File |
|---|---|
| Browser session: navigation, thumbnails, download-and-open | `MacMTPApp/FileBrowserSession.swift` |
| Connecting a session to a real device | `MacMTPApp/FileBrowserSession+Live.swift` |
| Single-session coordination | `MacMTPApp/FileBrowserController.swift` |
| Main window: device sidebar plus file detail | `MacMTPApp/ContentView.swift` |
| File browser pane | `MacMTPApp/FileBrowserView.swift`, `MacMTPApp/FileGridView.swift` |
| Backend contract | `MacMTPFileProvider/MTP/MTPBackend.swift` |
| Real MTP implementation | `MacMTPFileProvider/MTP/LibMTPBackend.swift` |
| Serialized USB session | `MacMTPFileProvider/MTP/MTPDeviceSession.swift` |
| Directory cache | `MacMTPFileProvider/MTP/MTPFolderCache.swift` |
| Measured constants | `MacMTPFileProvider/MTP/MTPTuning.swift` |
| Device discovery UI | `MacMTPApp/MTPDeviceDiscoveryController.swift` |

`MacMTPFileProvider/MTP` is a historical directory name. Its contents are the
framework-independent MTP core; both the File Provider adapter and, later, the
FSKit adapter that replaced it were deleted, but the core they shared was not.

## Invariants

- Identity is storage plus path, never an MTP object handle.
- A child is addressable only after its parent has been listed in this session.
- libmtp access is serialized through `MTPDeviceSession`.
- Only one `MTPDeviceSession`/`LibMTPBackend` pair is open at a time. The app
  process owns it directly while a `FileBrowserSession` is open — there is no
  separate extension process to hand it off to. Selecting another device in
  the sidebar therefore closes the open session before opening the new one,
  and
  `MTPDeviceDiscoveryController.setDeviceAccessSuspended` is called by that
  session's lifecycle so background discovery doesn't reopen a competing
  handle.
- There is one window. `ContentView` is a `NavigationSplitView`: discovered
  devices in the sidebar, and the selected device's files (or its status)
  beside them. Selecting a ready device opens its session.
- The browser is read-only as a UI-level choice, not an OS-enforced one:
  `MTPBackend`'s write path (`createFolder`/`createFile`/`deleteItem`/
  `moveItem`/`replaceContents`) is real and exercised by `FakeMTPBackend`-backed
  tests, but `FileBrowserView` exposes no write actions yet.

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

Browsing a real device just needs the app running with an unlocked phone in
File Transfer mode — no extension to enable, no profile to install.
