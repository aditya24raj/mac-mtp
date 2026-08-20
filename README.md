# mac-mtp File Provider proof of concept

This repository contains a macOS app and a **Replicated File Provider** extension. It proves that an Android MTP hierarchy can appear in Finder without pretending that MTP is a POSIX filesystem. Phase 2D detects real devices with libmtp/libusb, creates one stable File Provider domain per connected phone, enumerates real folders in bounded pages, and downloads requested files on demand.

The app scans USB every three seconds and reports each detected Android device's manufacturer, model, serial number, USB IDs, and MTP storage metadata. A connected device's metadata is reused between scans so the app does not fight the extension for the MTP session, and is re-read about once a minute so storage inserted after connection still appears; a re-read that fails keeps the last known-good descriptor rather than reporting a false disconnect. Ready devices are persisted in the shared App Group and synchronized with Finder: connecting a phone adds its domain and disconnecting it removes that domain within the next scan cycle. Monitoring continues when the app window is closed, every successful scan retries reconciliation, and a device update arriving during a File Provider operation replaces the older pending update. When the extension owns the MTP interface, a lightweight libusb presence check prevents that expected exclusivity from being mistaken for a physical disconnect.

For a connected Pixel, Finder should show the phone's real hierarchy, for example:

```text
Pixel 6a                           dynamic domain display name
└── Internal shared storage        MTP storage:00010001
    ├── DCIM
    ├── Download
    └── …                           real MTP objects
```

`Mac MTP` is the static app/provider brand. The phone model is the runtime `NSFileProviderDomain` display name. Each device enumerates its MTP storages directly under its synthetic domain root. Item identifiers repeat across devices because File Provider scopes them to their domain. Two fake device domains remain available from the app as deterministic development fixtures.

## Project structure

- `Native/CLibMTP` exposes Homebrew's libmtp C headers to Swift through a small Clang module, plus the version-pinned bulk-property shim and a standalone harness that exercises the shim against a stubbed property query.
- `MacMTPApp/LibMTPDeviceDiscovery.swift` performs serialized, off-main-thread device discovery and copies all C-owned metadata into immutable Swift values before closing the MTP session.
- `Shared/MTPDeviceDescriptor.swift` models real device/storage discovery output and derives a deterministic, privacy-preserving identity from the serial number, with USB location as the fallback.
- `Shared/MTPDeviceRegistry.swift` stores ready-device descriptors and browse metadata locations in the shared App Group so the separately launched extension can resolve a domain back to its USB device.
- `Shared/FakeDeviceDescriptor.swift` models discovery output: stable device identity, user-visible name, and fixture selection. The app, extension, and tests compile this same Foundation-only source.
- `MacMTP` is the SwiftUI containing app. It synchronizes ready real devices automatically and provides Connect/Disconnect actions for the optional fake fixtures.
- `MacMTPFileProvider` is the embedded `com.apple.fileprovider-nonui` app extension. macOS creates a separate extension instance for each domain; the instance selects the matching device backend from `domain.identifier`.
- `MacMTPFileProvider/MTP` is independent of FileProvider. It contains `MTPItemID`, `MTPItem`, the async `MTPBackend` protocol, `MTPTransferProgress`, the bounded `MTPMetadataCache`, the immutable `FakeMTPBackend`, and the read-only `LibMTPBackend`.
- `MacMTPTests` compiles the backend and File Provider adapter sources into a small logic-test bundle. This keeps the proof of concept free of an extra framework while testing stable MTP identities, materialized bytes, metadata mapping, repeated and paged enumeration, and the complete working set.

The intended replacement boundary is:

```text
Finder → File Provider extension → MTPBackend → LibMTPBackend → libmtp/libusb → Android
                                             ↘ FakeMTPBackend (fixtures)
```

Item identity is the storage plus the object's path. MTP object handles were the obvious choice, and the spec treats them as the identity, but this responder renumbers them: observed on a Pixel 6a inside a single connection, `DCIM/Camera` moved from handle 27 to 4804 while handle 27 was reassigned to a different folder. A cached handle can therefore resolve to the *wrong* object rather than merely a missing one, which would mean Finder copying the wrong bytes. File Provider separately requires item identifiers to stay stable across extension relaunches, which handle-derived identifiers cannot promise. Handles are still used, but only as a per-session cache discovered by listing a folder, and a content fetch re-reads the object's name and size to confirm the handle still names it before transferring. Thumbnails skip that check and self-heal instead, because at 13 ms each a verification round trip would double their cost and a stale preview corrects itself.

The real backend maintains a bounded durable metadata snapshot for synchronous File Provider lookups, serializes USB operations through a persistent uncached per-domain session, and downloads a file into File Provider's temporary volume when Finder materializes it. A download reports transferred bytes to Finder's copy progress and aborts from libmtp's progress callback when Finder cancels it. Folder enumeration always starts from live child handles; the durable cache is never treated as folder contents. Small folders read metadata individually, while containers with at least 100 children — storage roots included, since MTP reports their objects with parent object 0 — use a depth-one bulk MTP property query and then serve Finder's pages from that verified live snapshot. Devices that reject the bulk query retain the slower per-item fallback. Isolated handles for objects Android removed before their metadata could be read are skipped.

An object is only addressable after its parent folder has been listed in the current MTP session. Measured on a Pixel 6a: from a fresh session that listed only the storage root, requesting metadata, a thumbnail, or content for a photo in `DCIM/Camera` fails on all three, and listing that folder fails too; walking the storage root, then `DCIM`, then `Camera` makes every one of them succeed. The durable metadata snapshot is what makes this reachable, since it answers lookups without touching USB and so lets File Provider ask to open a file whose folder this process never listed — which is exactly what happens after a reconnect or an extension relaunch. The backend therefore walks the cached ancestor chain and lists any container the session has not listed yet before touching an object.

The libmtp handle is opened once per device and deliberately never released. Releasing it and reopening inside the same process returns a handle that accepts commands but fails every metadata, thumbnail, and content request, measured on a Pixel 6a and independent of re-detecting the raw device list. Because the backend used to close its handle after any failed operation, a single transient error left the whole extension process unable to read anything until the system happened to relaunch it.

Finder previews come from `NSFileProviderThumbnailing`, backed by libmtp's embedded-thumbnail request. Without it macOS renders a photo folder by materializing every file through `fetchContents`, which on MTP is a multi-megabyte serialized download per icon. Items whose device has no preview report that rather than falling back to a download, and a device that does not implement the request at all is left alone for a minute before being tried again.

That last rule only applies until a device answers once. libmtp reports "this object has no embedded preview" and "the request failed" the same way, so a phone that is locked or whose session is contended produces a run of misses indistinguishable from a responder that cannot do thumbnails at all — observed on a Pixel 6a that had been serving them ten at a time, backed off after a burst of session failures, which took every icon in view generic for a minute. Finder caches a reported absence, so they stayed generic well after the minute was up. One preview settles that the responder implements the request, and after that no run of misses is allowed to withdraw previews again.

The shim reproduces libmtp structure layouts that are not part of its public headers, so a different libmtp could return plausible but wrong names and sizes instead of an error. Three checks contain that: the shim refuses to run unless the compiled-against libmtp matches the pinned version, it rejects any property whose PTP data type is not the expected one, and the backend re-reads a sample of each bulk result through the supported per-object call before trusting it. A sample that disagrees disables the bulk path for the rest of the session and falls back.

## Why this matches current File Provider behavior

Apple's replicated provider architecture has the system store and manage local replicas. Opening a dataless file calls `fetchContents`; this extension writes the complete fake object into `NSFileProviderManager.temporaryDirectoryURL()` and hands that URL to the system. Opening a folder calls its enumerator, which returns only the folder's immediate MTP children.

Each domain's extension instance resolves the saved device descriptor from the App Group whenever macOS launches it. The real-device working set is deliberately bounded to storage roots so fileproviderd does not ingest every previously browsed phone object before servicing interactive Finder requests. Browse metadata is persisted after enumeration activity settles instead of rewriting the full snapshot after every page, and is flushed immediately when a folder's last page completes so a relaunched extension can still resolve that container. The snapshot holds a bounded number of least-recently-used items, never evicting storage roots, because the whole file is decoded during extension initialization.

A permanently hidden placeholder domain is registered alongside the device domains. Finder labels a provider's Location with the containing app's name alone while that provider owns a single domain, and only composes `Mac MTP - Pixel 6a` once it owns two or more, so a single connected phone would otherwise appear as an unhelpful `Mac MTP`. Holding the count above one restores the phone's name. The placeholder is never shown, serves an empty root because macOS enumerates hidden domains too, and uses an identifier outside both device identifier prefixes so that every domain removal path ignores it. That naming rule is undocumented; if a future macOS stops honoring it the Location falls back to the app's name rather than breaking.

The other half of that label is the provider's own name, which Finder takes from the containing app bundle's filename — `PRODUCT_NAME`, hence `Mac MTP.app`. Setting `CFBundleDisplayName` or `CFBundleName` does not change it: with all three keys reading `Mac MTP`, `fileproviderctl dump` still reported `mac-mtp` across a rebuild, a `pluginkit -a`, and a `fileproviderd` restart, and only renaming the product fixed it.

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
5. Under **Connected Android devices**, wait for **Available in Finder**. If macOS asks you to enable the extension, open **System Settings → General → Login Items & Extensions → File Providers**, enable **Mac MTP**, and return to the app.
6. In Finder, select the Location named **Mac MTP - <phone>**. Expand its storage and folders; opening a file should download it from the phone and launch its normal macOS application.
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

The bulk-property shim cannot run inside that bundle because it needs libmtp and a device. Its pure logic — property-type validation, the UINT32/UINT64 size split, allocation ownership — is covered by a standalone harness that links a stubbed property query instead of libmtp:

```sh
clang -fsanitize=address -g -O1 -Wall \
  -INative/CLibMTP -I/opt/homebrew/include -I/opt/homebrew/include/libusb-1.0 \
  Native/CLibMTP/Tests/shim_harness.c -o /tmp/shim_harness && /tmp/shim_harness
```

## Remove or reset development domains

Use the containing app rather than deleting anything under `~/Library/CloudStorage`:

- A device-row **Disconnect** removes only that device's domain; **Connect** re-adds the same stable identifier.
- **Remove All** removes only the legacy domain and the two fake fixture domains. Real domains continue to track physically connected devices.
- **Reset All** removes those managed domains with `.removeAll` and recreates both fake devices. Use it after changing fake identifiers, metadata, versions, or hierarchy.
- Fake fixtures are opt-in. App launch removes fixture domains left over from an earlier development run instead of reconnecting them automatically.
- To uninstall the prototype, click **Remove All** first, stop the app, and then delete the built app.

The code intentionally never calls `removeAllDomains`; it filters by its managed identifier prefix so future unrelated domains are preserved.

## Logs and diagnostics

Domain registration/removal is logged with category `FileProviderDomain`. Extension initialization, enumeration, lookup, content fetch, and thumbnails use subsystem `dev.macmtp.prototype`. Enumeration, child listing, bulk metadata, and thumbnail batches all report their durations, which is what separates MTP cost from File Provider replication cost when a folder feels slow.

Note that `log` is a zsh builtin; use `/usr/bin/log` explicitly. Info-level messages are not written to the persistent store, so `log stream` is required to watch a live reproduction.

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

## Deliberate Phase 2D limits

The implementation is read-only. There is no upload, create, edit, rename, move, delete, or trash. The change feed exists only to finish delivering a folder that the first enumeration reported short (see below); it never reports deletions, so a file removed on the phone stays visible until Finder re-reads the folder. A sync anchor this build cannot read is reported as expired so Finder re-reads the container instead of being stranded on a listing from an older build.

Because identity is the path, renaming or moving a file on the phone reads as a delete plus a create, and two objects with the same name in one folder would collide. Changing the identifier format also invalidates File Provider's stored identifiers: after upgrading from a build that identified items by object handle, already-browsed folders report missing items until the domain is recreated by reconnecting the phone or using **Reset Finder**. Stale identifiers are rejected rather than resolved, so the failure is a visible error rather than the wrong file.

The fixture rig's working set publishes only the storage roots, matching `LibMTPBackend`. Walking the whole tree there made the rig actively misleading: fileproviderd ingested every item at connect, so a large folder was already in the replica before Finder opened it and appeared fast for a reason no real device shares.

That per-item cost is not something the provider can influence. Measured with the fixture rig at 2000 items, which involves no device at all: 8.83 ms per item as shipped, 8.24 ms when the items carry no size, no dates, and a generic content type, and 8.51 ms with identifiers shortened from paths to a few characters. Two runs of the same build differ by 4%, so none of those differences are real. Raise `FakeMTPBackend.largeFolderItemCount`, rebuild, and launch the app with `--reset-fixtures` to repeat it; the flag recreates the fixture domains, which is what makes a folder cold again without unplugging a phone.

Opening a very large folder for the first time after a connect is dominated by macOS, not by MTP. Measured on a Pixel 6a with a 1916-file camera folder: listing every child handle and reading full metadata for all of them takes about 1.8 seconds, while File Provider then spends roughly 15 ms per item building its local replica, or about 15 more seconds.

That replication cost cannot be avoided, but it does not have to be spent behind an empty window. File Provider commits an `enumerateItems` pass as a unit, so paging it changes nothing about when Finder paints — a folder stays blank until the last page lands. The provider therefore reports the first 100 items and calls `finishEnumerating(upTo: nil)`, which is a deliberate under-report: the folder paints in about a second, and the withheld items follow through the change feed in batches of 250, each batch committing and repainting as it arrives.

The delivery channel is the **working set**, not the folder's own enumerator. A replicated provider is only pulled for changes through the working set; signalling a folder container succeeds and then nothing happens, which is measurable as a first chunk with no batches behind it. `FolderRemainderQueue` is the hand-off: a folder enumerator records what it withheld, the working-set enumerator drains the queue oldest-first, and `moreComing` keeps the system coming back so only the first batch needs `signalEnumerator(for: .workingSet)`. Items delivered this way carry their parent identifier and land in the folder. Batches read the same folder snapshot the first chunk came from, so filling a window does not re-read the device partway through. The queue is in-memory: after a relaunch a half-filled folder is filled from the top the next time Finder opens it.

Measured on a Pixel 6a's 1918-item camera folder: the first 100 items handed over 2.3 seconds after the folder was opened, a batch every 0.7 seconds after that, and the last batch handed over at 9.4 seconds. The streaming phase ran at about 2.9 ms per item against the 15 ms per item a single enumeration pass costs, so batching through the change feed turned out to be substantially cheaper overall rather than the small extra cost the round trips predicted.

Every one of those numbers is a hand-off to fileproviderd, not a repaint. The provider stops measuring when fileproviderd takes a batch and has no view of what Finder does with it, so none of them should be read as when the folder appeared. Watched rather than logged, that folder was blank for eight seconds and then filled — five seconds after its first hundred items had been handed over, and matching when Finder asked for its first thumbnail, which it only does for rows it is showing.

That gap is what sets the first chunk's size. Finder draws nothing until fileproviderd has committed the whole enumeration pass, and an item recorded by an enumeration is charged at materialization priority: roughly 50 ms each, against roughly 3 ms for the same item arriving later as a change, which is visible in fileproviderd's own job log as `why:materialization sched:userInitiated` against `why:itemChangedRemotely sched:utility`. A hundred items therefore bought five seconds of blank window. Reading a batch's per-item cost off the streaming cadence and applying it to the first pass is the mistake to avoid here: the two paths differ by more than an order of magnitude.

The first chunk is thirty, matching the cutoff below which a folder is reported whole, and that is a choice about the wait rather than about the cost. Every folder that fits arrives complete at thirty items, so thirty is the wait a person learns from using this; a large folder that opened on five would beat that and then charge a second, unexpected wait for the step after it. One length of wait everywhere, and a large folder's first step holds about what a whole small folder does. It is paid for in blank window — a third of a second to a second and a half, depending on whether the storage root's 9 to 15 ms an item or the mid-fill 50 ms applies — where five was nearly free. Five is what to return to if a large folder reads as slow to open.

Batches after that carry thirty items each, the same thirty again. Measured against that camera folder a batch comes back in about 50 ms plus 4 ms an item, so thirty is roughly 170 ms and a hundred roughly 450 ms.

Thirty is below Finder's repaint window, and deliberately so, against the measurements in the next paragraph rather than in ignorance of them. A fill that steps by the amount the first pass already delivered asks for the wait a person has learned, once, however large the folder is, where stepping to a hundred afterwards is a longer wait arriving exactly where the shorter one was expected. What it costs is round trips that buy no extra repaint: a 1918-item folder becomes about 64 batches where 19 carried it before, each a few milliseconds of provider work. Raise it back toward a hundred if a fill takes visibly longer to finish, since the repaints were already being coalesced and the round trips are the only thing that changed.

Sizing batches for repaints alone is finished, and the reason is worth stating before anyone re-derives it. A captured fill delivers a 1918-item folder as nineteen batches of a hundred, evenly spaced 400 to 550 ms apart, at 4 to 6 ms of provider work each — and it arrives on screen as roughly two updates. Three shapes have now been measured against the window rather than the log: batches of 1, 2, 3, 4, 5, 5 inside 300 ms drew once; a hundred every 460 ms drew about twice; 250 every 1050 ms drew each time and read as chugging. Repaints only separate at around a second, so **there is a floor on how often a folder can be seen to grow, and it is not ours**. A hundred items is one full repaint per window; smaller only adds round trips to the same number of redraws, larger trades a slightly shorter fill for visible steps.

A folder small enough to fit in one pass is reported whole and never uses the change feed at all. The cutoff is thirty items. Since MTP takes no offset or limit, the whole listing has already been read by the time the first chunk is sliced out of it, so withholding the rest of a small folder buys no device work — it only splits the folder across two commits that Finder paints on its own schedule.

That split is what a storage root looked like. Opened cold, a 26-entry root showed **one folder** and then sat for two to three seconds before the rest appeared, and neither half of that is where it looks. The provider handed over five items 94 ms into the enumeration and the other twenty-one at 150 ms — a 55 ms round trip, not seconds — and fileproviderd had persisted all 26 within 400 ms. The delay is Finder redrawing for the second commit. The single visible folder is the other half: sorted, this root's first five entries are `.$Trash$`, `.mixplorer`, `.recycle`, `.trash-storage`, and `Alarms`, so a chunk sized in items paid out one visible row. **The first chunk is spent in rows, not items, and a storage root is exactly where the hidden ones cluster.** A folder listing therefore hands hidden entries over last: within visible and hidden the name order is unchanged, but a chunk sized in items now buys that many rows for the same replication cost, and the dot-prefixed entries arrive at the end of a fill where nothing is waiting on them. Finder sorts what it displays for itself, so this changes only which items are in the first chunk — the part someone waits on — and nothing about how a folder looks. A dot prefix is the whole test, since File Provider exposes no hidden flag for a provider to set.

The same capture prices the pass this replaces it with: the 26 items persisted at 9 to 15 ms each at `sched:userInitiated`, which agrees with the fixture rig's 8.8 ms rather than the ~50 ms read off a camera folder mid-fill. A folder under the cutoff starts no fill, so nothing competes with its pass, and thirty items is about a third of a second of blank window at worst against a second commit the user reads as a stall. An earlier capture had this same root delivered complete in 165 ms, six seconds after Finder learned it existed; those six seconds are Finder's own, before it asks the provider anything, and they are not what this changes.

What decides that size is that **Finder coalesces its redraws, so batch granularity is not what anyone sees**. Batches of 1, 2, 3, 4, 5, 5 delivered inside about 300 ms — an attempt to make the opening of a fill feel continuous — arrived on screen as a single jump of twenty items: six round trips bought one repaint. Batches a second apart each drew separately, which is why a fill capped at 250 read as a fast start followed by six visible chugs. The window sits between those, and a batch below it costs a round trip for nothing. So a batch sized for repaints alone wants to be as large as it can while still landing above the window — a hundred, at roughly 450 ms — and anything smaller adds round trips to the same number of redraws. The shipped thirty accepts exactly that cost, having chosen a single consistent wait over the fewest round trips; what these numbers still settle is that the merging is expected rather than a symptom, so a fill arriving in a few big jumps is not evidence of anything wrong.

Nothing about the fill's pace is the provider's to tune. Each 250-item batch is 11 ms of work here — a slice of a folder already in memory, never touching USB — against a batch arriving roughly every 890 ms, so the cadence is entirely fileproviderd's persist scheduling. Both halves are logged for that reason. An earlier theory that thumbnails were stalling the fill by competing for the single USB queue did not survive it: their timestamps put them 1.7 seconds after a stall began, and a batch landed while they were still draining. If the signal fails the folder is left showing a prefix it claimed was complete until Finder reopens it, which is logged as an error.

The 2.3 seconds before that first paint is the device, and it does not decompose the way the two calls suggest. Listing the folder's child handles measured 1420 ms and the bulk property query 1197 ms, and since only the second carries metadata — the first exists to confirm it — serving the bulk read alone and confirming it afterwards looked like it should halve the wait. It does not. Measured that way the bulk query on the same folder took 2890 ms by itself and first paint got worse, 2.3 seconds to 3.0 seconds: listing the children is what makes the responder produce that folder, and the bulk query was cheap because it followed one. The total is the same either way, so the two reads are not separable and neither can be moved off the interactive path. The attempt also charged every small folder a bulk read it then discarded, 22 ms of a 24 ms folder and 101 ms of a 393 ms one. MTP additionally takes no offset or limit on either call, so there is no partial read to ask for. First paint is therefore floored by reading the whole folder, and only a durable per-folder listing could beat it.

A consequence is that browsed folder contents enter the working set, where previously only storage roots did. That bound exists because publishing everything at connect made fileproviderd ingest tens of thousands of records ahead of interactive requests; streaming 250 at a time after a folder has already painted is a different cost, but it is a departure from that policy rather than an exception the policy anticipated.

An isolated 146-item folder shows the same split — 426 ms of MTP work against 2.2 seconds of replication. That replication cost is repaid on every reconnect because disconnecting removes the domain; keeping domains registered would avoid it at the price of phones lingering in Finder and replicas accumulating per device. Metadata is learned as folders are browsed. Very large folders use a version-pinned libmtp bulk-property shim; an incompatible device or libmtp falls back to serialized per-object metadata and can therefore remain slow. Disconnecting a phone removes its domain and local File Provider replica, while reconnecting recreates the same stable domain identity. Domain cleanup requires the app process to remain running; closing its window is supported, but explicitly quitting the app also stops USB monitoring. File Provider domains intentionally outlive their containing app, so stopping from Xcode alone does not remove an already registered real-device Location.

Discovery currently polls rather than using a native hot-plug callback. Before distribution, replace the local Homebrew archives with universal dependencies built for the supported deployment target and complete dependency licensing/notice work.

MTP allows one session per device and a libmtp device handle is not thread-safe, so every operation for a domain is serialized on a single queue. A large download therefore delays metadata requests queued behind it; Finder shows real transfer progress and cancelling a copy aborts the transfer promptly, and a request cancelled while still queued releases its turn without touching USB, but an in-flight transfer cannot run concurrently with an interactive lookup.

Order on that one queue is the only freedom serialization leaves, and plain FIFO
spent it badly. Finder asks for previews a screenful at a time and each costs
about 13 ms, so a folder opened while a previous folder's thumbnails were still
draining waited behind every one of them before its own child list even started —
a wait proportional to however many previews happened to be outstanding, not to
anything about the folder being opened. `MTPUSBScheduler` therefore holds two
lanes and takes interactive work first: enumeration, metadata, and transfers in
one, previews in the other. What that removes is the backlog, not the call in
front of it. A blocking libmtp call cannot be preempted once it has started, so
an opened folder still waits for the one operation in flight, and delaying a
preview costs a generic icon that the next enumeration corrects. The listing a
thumbnail may have to do first to make its object addressable stays interactive,
since it happens at most once per folder per freshness window where previews
arrive by the dozen.

Note that this is not the fix for the stalls measured during a working-set fill.
That theory was tested and did not survive: the thumbnails were 1.7 seconds late
to the stall and a batch landed while they were still draining, and the fill's
cadence is fileproviderd's persist scheduling rather than anything queued here.
The lanes are for the interactive request arriving behind a backlog, which is a
different complaint that happens to involve the same queue.
