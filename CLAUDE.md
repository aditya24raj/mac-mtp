# mac-mtp

An Android phone's MTP storage, shown in Finder as a File Provider domain.

This file is the map. `README.md` is the long-form reference; `Docs/Measurements.md`
holds what was measured to arrive at every constant. Start here.

## The one-paragraph version

Two processes. The **app** (`MacMTPApp/`) watches USB and keeps Finder's list of
Locations matching the phones that are plugged in — one `NSFileProviderDomain`
per ready device. The **extension** (`MacMTPFileProvider/`) is what Finder
actually talks to: macOS launches one instance per domain, and it answers
lookups, folder listings, downloads, uploads, and thumbnails by talking to
libmtp over a single serialized USB queue. They share nothing but an App Group
directory (`Shared/`), which is how the extension resolves a domain back to a
USB device and how transfer progress gets back to the app's Transfers panel.

```text
Finder → File Provider extension → MTPBackend → LibMTPBackend → MTPDeviceSession → libmtp/libusb → Android
```

## Where things are

| Reading | |
|---|---|
| `MacMTPFileProvider/FileProviderExtension.swift` | Every method Finder calls. All six share one `perform` skeleton; each method is just its MTP logic plus the shape of its reply. |
| `MacMTPFileProvider/FileProviderEnumerator.swift` | Folder listing and the working-set change feed. Where a large folder gets reported short and topped up. |
| `MacMTPFileProvider/FolderRemainderQueue.swift` | What each browsed folder still owes Finder. The hand-off between a folder's enumerator and the working set's. |
| `MacMTPFileProvider/MTP/MTPBackend.swift` | The protocol, the errors, and two trivial backends. |
| `MacMTPFileProvider/MTP/LibMTPBackend.swift` | The real one. Reads and writes objects. Still the biggest thing left to understand. |
| `MacMTPFileProvider/MTP/MTPFolderCache.swift` | What this session has read, and the read already in flight for a folder nobody has an answer for yet. |
| `MacMTPFileProvider/MTP/LibMTPBulkMetadata.swift` | Reading a folder in three transactions instead of one per child, and when this device may still be asked. |
| `MacMTPFileProvider/MTP/LibMTPEventReader.swift` | The interrupt endpoint the phone announces its own changes on. Outlives any one backend, on purpose. |
| `MacMTPFileProvider/MTP/MTPDeviceSession.swift` | The one place USB is touched: one queue, two lanes, one never-released libmtp handle. |
| `MacMTPFileProvider/MTP/MTPTuning.swift` | **Every measured constant, on one screen.** Read this early. |

| App | |
|---|---|
| `MacMTPApp/MTPDeviceDiscoveryController.swift` | USB hotplug, and the three cases that still need a clock. |
| `MacMTPApp/DomainController.swift` | Reconciles connected phones against Finder's domains. |
| `MacMTPApp/DiagnosticsCommand.swift` | The Terminal command a bug reporter is handed, and why the app cannot collect the logs itself. |
| `MacMTPApp/TransferWindow.swift` | The Transfers panel: when it appears, and how tall it is. Finder's own copy sheet shows no progress, which is why it exists. |
| `MacMTPApp/TransferWindowContent.swift` | What is drawn in that panel. Meets the file above at `contentHeight`. |

## Four things that will otherwise surprise you

**Identity is the path, not the object handle.** MTP is object-oriented and the
spec treats handles as identity, but Android renumbers them mid-connection — a
cached handle can resolve to the *wrong* object. `MTPItemID` is
`storage + path components`. Handles are a per-session cache, discovered by
listing a parent. See `Docs/Measurements.md#handles-renumber`.

**An object is only addressable after its parent folder has been listed in this
session.** That is why the durable metadata snapshot (`MTPMetadataCache`) exists
and why the backend walks down from the storage root before touching an object.
See `Docs/Measurements.md#parent-must-be-listed`.

**A folder's first enumeration deliberately lies.** Finder cannot paint a
partial pass, so a large folder reports its first five items and calls
`finishEnumerating`. The withheld items — and a re-read, when the listing served
was already stale — are owed back through the working set. Both halves are armed
together by the enumeration that incurred them, because that pass is the only
authority on either. See `Docs/Measurements.md#debt-is-armed-by-the-enumeration`.

**Everything is one USB operation at a time.** libmtp's handle is not
thread-safe, so ordering is the only freedom there is. Thumbnails run in the
deferrable lane so a folder someone just opened does not queue behind a
screenful of previews.

## Before you change a constant

Every number in `MTPTuning` is a finding, not a preference, and several of them
record the simpler thing being tried first and losing. `Docs/Measurements.md`
says what each one cost to arrive at. Change one only with a measurement that
says otherwise.

## Build and test

```bash
xcodebuild build-for-testing -project MacMTP.xcodeproj -scheme MacMTP -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/dd
```

```bash
xcodebuild test-without-building -project MacMTP.xcodeproj -scheme MacMTP -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/dd
```

Tests are a pure logic bundle: they compile the backend and File Provider
adapter sources directly and never link libmtp. `FakeMTPBackend` in
`MacMTPTests/` is a deterministic in-memory device for them — it is not part of
the shipped app, and there is no way to mount it in Finder.

A green `TEST SUCCEEDED` has been seen running a stale bundle. If a result
surprises you, check that `build-for-testing` actually compiled something.

Real-device work needs a phone: unlock it, choose **File Transfer**, and close
Android File Transfer or anything else holding the MTP session.
