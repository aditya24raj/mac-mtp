# mac-mtp File Provider proof of concept

This repository contains a macOS app and a **Replicated File Provider** extension. It proves that an Android MTP hierarchy can appear in Finder without pretending that MTP is a POSIX filesystem. Phase 2D detects real devices with libmtp/libusb, creates one stable File Provider domain per connected phone, enumerates real folders in bounded pages, and downloads requested files on demand.

The app scans USB when libusb's hotplug callbacks say the bus changed, and reports each detected Android device's manufacturer, model, serial number, USB IDs, and MTP storage metadata. Attach and detach therefore land in Finder as fast as the USB stack reports them rather than up to a scan period later, and an idle Mac enumerates USB a tenth as often. Three cases still need a clock rather than an event: a reconcile every thirty seconds retries a domain removal macOS rejected earlier and re-reads a connected device's storage about once a minute, so storage inserted after connection still appears; a device that is attached but not yet `.ready` is polled every three seconds, because unlocking the phone and choosing File Transfer produces no USB event; and if hotplug cannot be armed at all, the old three-second poll takes over unchanged. A connected device's metadata is reused between scans so the app does not fight the extension for the MTP session, and a re-read that fails keeps the last known-good descriptor rather than reporting a false disconnect. Ready devices are persisted in the shared App Group and synchronized with Finder: connecting a phone adds its domain and disconnecting it removes that domain. Monitoring continues when the app window is closed, every successful scan retries reconciliation, and a device update arriving during a File Provider operation replaces the older pending update. When the extension owns the MTP interface, a lightweight libusb presence check prevents that expected exclusivity from being mistaken for a physical disconnect.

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

- `Native/CLibMTP` exposes the vendored libmtp C headers to Swift through a small Clang module, plus the version-pinned bulk-property shim and a standalone harness that exercises the shim against a stubbed property query.
- `MacMTPApp/LibMTPDeviceDiscovery.swift` performs serialized, off-main-thread device discovery and copies all C-owned metadata into immutable Swift values before closing the MTP session.
- `Shared/MTPDeviceDescriptor.swift` models real device/storage discovery output and derives a deterministic, privacy-preserving identity from the serial number, with USB location as the fallback.
- `Shared/MTPDeviceRegistry.swift` stores ready-device descriptors and browse metadata locations in the shared App Group so the separately launched extension can resolve a domain back to its USB device.
- `Shared/FakeDeviceDescriptor.swift` models discovery output: stable device identity, user-visible name, and fixture selection. The app, extension, and tests compile this same Foundation-only source.
- `MacMTP` is the SwiftUI containing app. It synchronizes ready real devices automatically and provides Connect/Disconnect actions for the optional fake fixtures.
- `MacMTPFileProvider` is the embedded `com.apple.fileprovider-nonui` app extension. macOS creates a separate extension instance for each domain; the instance selects the matching device backend from `domain.identifier`.
- `MacMTPFileProvider/MTP` is independent of FileProvider. It contains `MTPItemID`, `MTPItem`, the async `MTPBackend` protocol, `MTPTransferProgress`, the bounded `MTPMetadataCache`, the device-event decoding in `MTPDeviceEvents`, `FakeMTPBackend`, and `LibMTPBackend`. `MTPBackend` covers both directions: enumeration and content fetch, plus folder creation, upload, delete, move/rename, and content replacement. Backends that cannot write inherit defaults reporting `writeUnsupported`.
- `MacMTPTests` compiles the backend and File Provider adapter sources into a small logic-test bundle. This keeps the proof of concept free of an extra framework while testing stable MTP identities, materialized bytes, metadata mapping, repeated and paged enumeration, the complete working set, and the write path against the fixture device.

The intended replacement boundary is:

```text
Finder → File Provider extension → MTPBackend → LibMTPBackend → libmtp/libusb → Android
                                             ↘ FakeMTPBackend (fixtures)
```

Item identity is the storage plus the object's path. MTP object handles were the obvious choice, and the spec treats them as the identity, but this responder renumbers them: observed on a Pixel 6a inside a single connection, `DCIM/Camera` moved from handle 27 to 4804 while handle 27 was reassigned to a different folder. A cached handle can therefore resolve to the *wrong* object rather than merely a missing one, which would mean Finder copying the wrong bytes. File Provider separately requires item identifiers to stay stable across extension relaunches, which handle-derived identifiers cannot promise. Handles are still used, but only as a per-session cache discovered by listing a folder, and a content fetch re-reads the object's name and size to confirm the handle still names it before transferring. Thumbnails skip that check and self-heal instead, because at 13 ms each a verification round trip would double their cost and a stale preview corrects itself.

The real backend maintains a bounded durable metadata snapshot for synchronous File Provider lookups, serializes USB operations through a persistent uncached per-domain session, and downloads a file into File Provider's temporary volume when Finder materializes it. A transfer in either direction reports its bytes to Finder's progress and aborts from libmtp's progress callback when Finder cancels it. Writes share that session and that queue, so an upload delays interactive requests behind it exactly as a download does. Folder enumeration always starts from live child handles; the durable cache is never treated as folder contents. Containers with at least eight children — storage roots included, since MTP reports their objects with parent object 0 — use a depth-one bulk MTP property query and then serve Finder's pages from that verified live snapshot; only folders below that read metadata one object at a time. Devices that reject the bulk query retain the slower per-item fallback, and a device that fails to answer it three folders running stops being asked. Isolated handles for objects Android removed before their metadata could be read are skipped.

An object is only addressable after its parent folder has been listed in the current MTP session. Measured on a Pixel 6a: from a fresh session that listed only the storage root, requesting metadata, a thumbnail, or content for a photo in `DCIM/Camera` fails on all three, and listing that folder fails too; walking the storage root, then `DCIM`, then `Camera` makes every one of them succeed. The durable metadata snapshot is what makes this reachable, since it answers lookups without touching USB and so lets File Provider ask to open a file whose folder this process never listed — which is exactly what happens after a reconnect or an extension relaunch. The backend therefore walks the cached ancestor chain and lists any container the session has not listed yet before touching an object.

The libmtp handle is opened once per device and deliberately never released. Releasing it and reopening inside the same process returns a handle that accepts commands but fails every metadata, thumbnail, and content request, measured on a Pixel 6a and independent of re-detecting the raw device list. Because the backend used to close its handle after any failed operation, a single transient error left the whole extension process unable to read anything until the system happened to relaunch it.

Finder previews come from `NSFileProviderThumbnailing`, backed by libmtp's embedded-thumbnail request. Without it macOS renders a photo folder by materializing every file through `fetchContents`, which on MTP is a multi-megabyte serialized download per icon. Items whose device has no preview report that rather than falling back to a download, and a device that does not implement the request at all is left alone for a minute before being tried again.

That last rule only applies until a device answers once. libmtp reports "this object has no embedded preview" and "the request failed" the same way, so a phone that is locked or whose session is contended produces a run of misses indistinguishable from a responder that cannot do thumbnails at all — observed on a Pixel 6a that had been serving them ten at a time, backed off after a burst of session failures, which took every icon in view generic for a minute. Finder caches a reported absence, so they stayed generic well after the minute was up. One preview settles that the responder implements the request, and after that no run of misses is allowed to withdraw previews again.

The shim reproduces libmtp structure layouts that are not part of its public headers, so a different libmtp could return plausible but wrong names and sizes instead of an error. Three checks contain that: the shim refuses to run unless the compiled-against libmtp matches the pinned version, it ignores any property whose PTP data type is not the expected one and refuses a response that names no child at all, and the backend re-reads a sample of a bulk result through the supported per-object call before trusting it. A sample that disagrees disables the bulk path for the rest of the session and falls back. That sample is taken once per device rather than once per folder, because what it tests is whether this build reads this libmtp's layout — a fact about the process, not about the folder — and a run where every sampled object had already been deleted is recorded as proving nothing rather than as agreement.

## Why this matches current File Provider behavior

Apple's replicated provider architecture has the system store and manage local replicas. Opening a dataless file calls `fetchContents`; this extension writes the complete fake object into `NSFileProviderManager.temporaryDirectoryURL()` and hands that URL to the system. Opening a folder calls its enumerator, which returns only the folder's immediate MTP children.

Each domain's extension instance resolves the saved device descriptor from the App Group whenever macOS launches it. The real-device working set is deliberately bounded to storage roots so fileproviderd does not ingest every previously browsed phone object before servicing interactive Finder requests. Browse metadata is persisted after enumeration activity settles instead of rewriting the full snapshot after every page, and is flushed immediately when a folder's last page completes so a relaunched extension can still resolve that container. The snapshot holds a bounded number of least-recently-used items, never evicting storage roots, because the whole file is decoded during extension initialization.

That snapshot is an index of a phone's file tree — every browsed folder and file name, with sizes and modification dates — written as plain JSON to `DeviceRegistry/Metadata/<device>-v3.json` in the App Group container. No file contents and no thumbnail data are stored. Because it is an index of somebody's phone rather than only a cache, its lifetime is bounded three ways rather than left to eviction: unplugging the phone deletes that device's snapshot, quitting the app deletes all of them, and any snapshot last written more than 24 hours ago is deleted at the next app launch. The third exists for the case where neither of the first two ran — a crash, a force quit, a machine that lost power — and it is swept at launch rather than at read time because a snapshot nobody reads is exactly the one that would otherwise outlive its purpose. Expiry costs a single cold browse, which is what makes a short window affordable.

`DeviceRegistry/devices.json` is held to the same lifetime, because it carries the phone's serial number. Unplugging already dropped it — reconciliation saves only the devices that are ready, so a disconnected phone leaves the file within one hotplug event — and quitting now deletes the file outright, since every domain is gone and nothing is left to resolve a descriptor for. The 24-hour bound needed one extra piece to be honest: the file is only rewritten when the device *list changes*, so a phone left plugged in for days would carry a modification date saying nothing had touched it since, and a date-based sweep would delete the descriptor of a device that is connected right now, out from under a live extension. Reconciliation therefore touches the file on every scan that finds the same devices, which makes its date mean "last seen connected" rather than "last edited". The bound is enforced in `loadDevices` rather than only in the sweep, so an extension the system launches before the app next runs cannot resolve an expired descriptor either.

`stableID` is an FNV-1a hash of the serial rather than the serial itself, so the domain identifier, the snapshot filename, and the transfer activity filename all avoid carrying it; `devices.json` is the only file that holds the raw value.

Persisting the *folder listing* cache was considered against the same standard and rejected. It would only pay off across extension relaunches — within a session the in-memory cache already covers it, and a reconnect recreates the domain and repays the ~15 s of replication regardless — so it buys a narrow win in exchange for a materially more complete on-disk record: the full contents of every folder opened, rather than an LRU sample of items touched. It would also have to drop `handlesByName` on load to stay correct, since this responder renumbers handles, so it could not even carry the handle discovery that makes a listing worth keeping.

A permanently hidden placeholder domain is registered alongside the device domains. Finder labels a provider's Location with the containing app's name alone while that provider owns a single domain, and only composes `Mac MTP - Pixel 6a` once it owns two or more, so a single connected phone would otherwise appear as an unhelpful `Mac MTP`. Holding the count above one restores the phone's name. The placeholder is never shown, serves an empty root because macOS enumerates hidden domains too, and uses an identifier outside both device identifier prefixes so that every domain removal path ignores it. That naming rule is undocumented; if a future macOS stops honoring it the Location falls back to the app's name rather than breaking.

The other half of that label is the provider's own name, which Finder takes from the containing app bundle's filename — `PRODUCT_NAME`, hence `Mac MTP.app`. Setting `CFBundleDisplayName` or `CFBundleName` does not change it: with all three keys reading `Mac MTP`, `fileproviderctl dump` still reported `mac-mtp` across a rebuild, a `pluginkit -a`, and a `fileproviderd` restart, and only renaming the product fixed it.

One lifecycle-driven adjustment to the backend API is a synchronous `cachedItem(for:)` metadata lookup. File Provider requires `enumerator(for:request:)` itself to return quickly and synchronously, including rejecting stale identifiers. The libmtp backend serves that lookup from its durable snapshot and never blocks this callback on USB.

`createItem`, `modifyItem`, and `deleteItem` are implemented against MTP's object operations: `LIBMTP_Create_Folder` and `LIBMTP_Send_File_From_File` for creation, `LIBMTP_Delete_Object` for deletion, and `LIBMTP_Move_Object` with `LIBMTP_Set_Object_Filename` for relocation. Items advertise read, write, rename, reparent, and delete capability according to their kind; a storage can be written into but never renamed, moved, or deleted, since MTP has no operation that does any of those to one. Trash support stays disabled on the domain, so Finder converts a delete into an immediate `deleteItem` and warns the user accordingly. See **The write path** below for what MTP's object model costs here.

Useful Apple references:

- [Replicated File Provider extension](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension)
- [Apple's File Provider sample](https://developer.apple.com/documentation/FileProvider/synchronizing-files-using-file-provider-extensions)
- [Synchronization, dataless items, and working sets](https://developer.apple.com/documentation/fileprovider/synchronizing-the-file-provider-extension)
- [File Provider temporary materialization directory](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/temporarydirectoryurl%28%29)
- [Finder sidebar icon configuration](https://developer.apple.com/documentation/fileprovider/setting-the-finder-sidebar-icon)

## Where copy progress is shown

Dragging a file out of the phone shows no progress in Finder. Its sheet reads
"Preparing to copy" for the entire download and then completes instantly. This
is a macOS limitation rather than a provider defect: copying out of a domain
materializes the whole object first and only then copies the now-local file, and
the sheet counts only the bytes it writes itself. Google Drive, a first-class
replicated provider, behaves identically on the same machine. Measured here on
2026-08-16 with a 597 MB file: `fetchContents` ran for 19.8 s while the
destination stayed at 0 bytes, then jumped to full size in one step.
`NSURLUbiquitousItemPercentDownloadedKey` is nil throughout, so Finder's own
file-icon indicator is indeterminate too — it can show that a download is
happening, never how far along it is.

What is accurate is the `Progress` the extension returns. Measured on a 103 MB
file, libmtp's callback fires 1700–1900 times a second with a usable total, and
the reported fraction tracks the bytes exactly. Double-clicking a file already
shows a real bar, because the system's own materialization sheet is driven by
that `Progress`; the copy sheet is separate machinery that is not.

The Transfers panel is where that number becomes visible. It stands in for the
sheet Finder cannot fill: it opens itself when a download starts and closes as
soon as the last one finishes — after three quarters of a second, not
immediately, because a copy of several files is a run of separate fetches and
closing on the gap between two of them would flap the panel once per file.
Closing it during a copy keeps it shut for the rest of that copy, and opening it
by hand takes it out of the automation's hands entirely. It works with every
other window closed, which is why it is AppKit owned by a controller rather than
a SwiftUI `Window` scene — a scene's content is only instantiated once it is
open, so it cannot be what decides to open it.

The panel is shaped like the copy window Finder puts up for the same operation,
measured off a screenshot showing both windows at once: 400 points wide, content
inset 16, a 32-point document icon, a bold line, a progress bar under it, the
file name, and a grey detail line at the bottom. The type is 11 point
throughout — the same file name runs at the same width in both windows, which
fixes the body size, and Finder's bold line is that size again in semibold
rather than a larger one. Finder's bold line names the destination folder; this one reads "Downloading
from <device>". Two differences from Finder's wording are deliberate. The
destination is genuinely unknown to a File Provider extension — it is asked for
an object's contents and Finder decides where the copy lands afterwards, without
telling it — so this names the source, which is the half that is known. And the
verb is "downloading" rather than "copying" because Finder's own window says
"Preparing to copy" for this entire period: two windows describing one operation
with the same verb and different progress is confusing, and the pull off the
phone is not the copy. Finder's copy is the sub-second step after it, which is
what its sheet is waiting for. Opening a file rather than copying it runs the
same pull, where "copying" would name something that never happens. The detail line carries the
byte counts, rate, and time remaining that Finder's cannot, which is the entire
reason the panel exists. There is no ✕ beside the bar, because cancelling means
reaching back into the extension and nothing in the app can do that yet; Finder's
window is still on screen and its ✕ still works. The panel holds what is in flight, plus any download that failed: a failure keeps
it open until it is closed by hand, and brings it back even if the panel was
dismissed earlier in that copy, because dismissing the progress is not the same
as declining to be told it broke. Closing the panel is what acknowledges one.
Cancelled transfers are not reported — somebody pressed ✕ or unplugged the phone,
and they know. There is no history beyond that, and the panel is sized to the
point: each row reports the height it
will actually occupy, which depends on whether its name took one line or two, so
there is no empty band under the last row. One file with a name that fits on one
line is 400×116 including the title bar; a name that wraps adds 14.

Two pieces of that layout are built the hard way, both because of the same
SwiftUI failure. A `Text` in this panel that is allowed to occupy a second line
aborts the process — AttributeGraph raises a precondition failure inside
`NSHostingView.layout()` — and it was bisected to exactly that: `lineLimit(1)`
survives, `lineLimit(2)` and `lineLimit(nil)` do not, with or without a pinned
height, and whether or not the hosting controller is the one sizing the window.
So the file name is broken into lines by `TransferNameLines`, which measures with
the same font and renders each line as its own single-line `Text`; and the panel
is sized by `TransferWindowContent.contentHeight(activeRows:)`, arithmetic over
constants the rows are pinned to, rather than by `.preferredContentSize` or a
`sizeThatFits` query — both of which ask SwiftUI to size the window from inside
its own layout pass, which is what the abort is.

That bar is drawn from two capsules rather than being a `ProgressView`. The stock
control is an `NSProgressIndicator` behind a representable, and in the live panel
it intermittently painted nothing at all: with a copy running, the row showed its
name and its byte counts with an empty gap where the bar belonged, then drew
normally for the next file. It could not be reproduced offscreen — not by
resizing the panel, not by driving it at the reporter's real update rate, not in
dark mode — which is exactly why the control is gone rather than worked around.
Two shapes have no view lifecycle to get wrong.

It is an `NSPanel` with `hidesOnDeactivate` off and `.nonactivatingPanel` set,
ordered in with `orderFrontRegardless()`. Every part of that is load-bearing. The
copy is started from Finder, so this app is not the active one: a plain window
ordered front from a background app lands *behind* whatever is frontmost, and a
panel that did not opt out of `hidesOnDeactivate` would vanish the moment Finder
came forward. It sits at ordinary window level, so it comes to the front once
when the copy starts and anything clicked afterwards covers it; floating level
pinned it above everything for the length of the copy, on top of whatever was
being read underneath. It is not made key either, so its controls draw in the
flat inactive greys until it is clicked — the same thing that happens to Finder's
copy window when it is not frontmost — and taking key to avoid that would pull
the keyboard out of the Finder window mid-drag.

Clicking the panel activates this app, which `.nonactivatingPanel` does not
appear to prevent. The consequence lands at the end of the copy: the app is now
active, its main window is above the Finder window the copy was started from, and
closing the panel reveals it. So an automatic close that finds the panel still
key calls `NSApp.deactivate()`, handing the front back to whatever was there
before. It is conditional on the panel being key — clicking through to the main
window during a copy is a request to be in this app, and deactivating then would
throw the person out of it. Neither the activation nor the hand-back can be
measured in the offscreen harness, which cannot hold activation at all; both were
established from what happens on a real desktop.

Only one file is ever in the panel at a time, and that is Finder's doing rather
than a limit here: it materializes a multi-file copy one object at a time, so
`fetchContents` for the second is not called until the first has finished.
Nothing would be gained by changing it. `MTPUSBExecutor` funnels every operation
through a single serial queue because the device has one MTP session, so two
concurrent fetches would queue behind each other on USB regardless — the second
row would read "Starting…" for the whole of the first transfer.

Both the panel's opening and its contents run off the monitor's `@Published`
activity, which publishes in `willSet` — so a subscriber that acts immediately
reads the *previous* value. Building the panel there made it open reading "No
transfers in progress" and size itself to that one line; the subscription hops to
the next run loop turn to avoid it.

Hiding Finder's own "Preparing to copy" window from here is not possible. Its
scripting dictionary has no progress-window class — `Finder window`, `clipping
window`, `information window`, `preferences window`, `desktop window`, and
nothing else — so Apple Events have nothing to address, and the Accessibility
APIs that could address it are unavailable to sandboxed apps. Doing it would mean
an unsandboxed helper the user grants Accessibility permission to, matching
Finder's window by title, and it would take away the only Cancel button a copy
has, since that window's ✕ is what aborts the transfer.

The two processes are connected through the App Group, which is the only channel
they share — `fileproviderd` launches the extension, not the app. Each extension
instance writes one small JSON report for its own domain, so concurrent devices
cannot overwrite each other and neither side merges anything. Two rules keep that
off the transfer path: reports are throttled to roughly seven a second rather
than written per callback, and the write itself is handed to a private queue so
the blocking libmtp call never waits on the filesystem.

The app reads on a Darwin notification and also polls — every two seconds when
idle, four times a second during a transfer. The poll is not just a backstop for
a missed notification: a report also goes stale by the passage of time. An
extension the system kills mid-download stops heartbeating, and only a clock can
notice that its transfer is never going to finish. Those are dropped rather than
shown as failed, since nothing observed them fail.

## The write path

Creating, deleting, renaming, moving, and editing all reach the phone. What
follows is what MTP's object model costs to support them, and where this
provider had to choose.

Verified end to end on a Pixel 6a (0x18d1:0x4ee1, File Transfer mode): create a
folder, upload two files, rename, move into a subfolder, edit contents in place,
delete a file, and delete the tree recursively — each confirmed against the
device by tearing the domain down and re-reading, so nothing was read back out
of the local replica. Uploaded bytes round-tripped SHA-256 identical, and the
content edit left no temporary object behind.

### A rename is a new identifier

Identity here is the storage plus the object's path, not the MTP object handle,
because this responder renumbers handles within one connection (see the note in
`MTPItemID`). That choice is what makes browsing safe and what makes renaming
awkward: the identifier of a renamed or moved item necessarily changes, and
File Provider identifiers are supposed to be stable for the life of an item.

`modifyItem` has one documented way to return a different identifier than it was
given — the merge: *"the item returned should carry the itemIdentifier of the
item with which the item will be merged as well as the resulting state of that
item. The system will then keep one of the items (the one whose itemIdentifier
was returned) and remove the other one from disk."* A rename is exactly that
shape, so that is what this provider does: apply the change on the device and
answer with the identifier of the path the object now occupies. The system keeps
the new one and drops the old.

This works and it is within the documented contract, but it is the load-bearing
assumption of the whole write path and it is worth naming as such. Two known
consequences:

- Renaming or moving a **folder** changes the identifier of everything below it.
  Only the folder itself is reported. Its descendants' old identifiers stop
  resolving, `item(for:)` answers `NSFileProviderErrorNoSuchItem` for them, and
  the system deletes them from disk and re-enumerates the folder at its new
  identifier. That is self-correcting but it is a bigger disturbance than a
  rename should be, and on a large folder it costs the replication described
  further down all over again.
- Nothing else may hold the old identifier. Anything that survived it — an alias,
  a recent item — is broken by the rename, the same way it would be by a delete.

The alternative is a durable synthetic identity: allocate an opaque ID the first
time an object is seen, persist the ID-to-path mapping alongside the metadata
snapshot, and rewrite paths under it on a move. That makes rename a metadata
change instead of a merge and fixes both consequences above. It also touches the
identifier format (and therefore every stored identifier), the snapshot decode
that is the largest fixed cost of a cold open, and handle resolution, which walks
the path down from the storage root. It was not done here. The write path was
built on path identity first so that the cost of the merge approach is something
observed rather than predicted.

### The root is not parent zero

Creating an object directly inside a storage takes
`LIBMTP_FILES_AND_FOLDERS_ROOT` (`0xFFFFFFFF`) as the parent handle, the same
sentinel enumeration uses — not zero. This is worth stating plainly because zero
looks correct and is wrong: the depth-one property query reports objects sitting
in a storage root with `ParentObject` 0, so zero is what the device *says* a root
child's parent is. It is not what the device *accepts* when creating one.
Android's responder maps the sentinel to the storage root in `SendObjectInfo` and
reads any other value as a real object handle.

Measured on a Pixel 6a: `mkdir` at the storage root with parent 0 fails with
`LIBMTP_Create_Folder: Could not send object info. Error 2009: PTP Invalid
Object Handle`, and succeeds with the sentinel. The same handle feeds uploads,
so both were broken by the same mistake.

The failure mode is worth knowing too, because it is quiet. `mkdir` returned
success and the folder appeared in the listing with a normal mode — the local
replica had accepted it — while the device had rejected it. Nothing in the shell
said so; only the extension's log did, and the phantom folder disappeared on the
next fresh enumeration. **A write that succeeds locally has not necessarily
reached the phone.** Verifying a write means re-reading it after the replica has
been discarded.

### Two objects, one name

MTP is happy to keep two objects with the same name in one folder. This provider
cannot represent that, because both would claim one identifier. So a create or a
move into an occupied name is refused before it reaches the device, with a fresh
listing rather than a cached one — a collision missed here is a duplicate
identifier, not a recoverable error. `createItem` reports it as a File Provider
collision carrying the item already sitting there, which lets the system resolve
it by bouncing one of the two aside.

This check is a property of the identity model rather than of Finder, which is
why it lives in the backend and not in the extension.

### Deleting

The domain has no trash, so Finder converts a delete into `deleteItem` directly
and warns that the item goes immediately. There is no undo below that line: MTP
has no recycle bin either.

A folder is emptied depth-first before it is removed. A responder is free to
refuse `DeleteObject` on a non-empty association and nothing in the protocol says
which will, so the recursion costs a round trip per object but behaves the same
everywhere. File Provider's recursive flag is honoured rather than assumed: a
non-empty folder deleted without it is refused with `directoryNotEmpty`.

Every delete resolves its handle and confirms the handle still names the expected
object first, for the same reason downloads do. A stale handle on this responder
resolves to a *different* object rather than to nothing, and deleting the wrong
file is the worst outcome available here.

### Editing a file in place

MTP cannot rewrite an object's bytes. Saving over a file is therefore upload,
delete, rename: the new contents go up under a temporary dot-prefixed name in the
same folder, the original is deleted, and the temporary object takes its name.
The upload comes first deliberately — the ordering that deletes first loses the
file outright if the phone fills up or is unplugged partway through. If the
delete fails, the temporary object is removed rather than left behind.

The identifier does not change across an edit, since the path does not.

### Moving between storages

Refused. `MoveObject` across storages is optional in MTP and Android responders
reject it. Copying instead would be a different operation with a different
failure mode, so this says so rather than pretending.

### One upload at a time

`NSExtensionFileProviderUploadPipelineDepth` is 1. There is one MTP session and
one USB queue per device, so concurrent `createItem` calls cannot overlap on the
wire anyway; allowing them only produces several outstanding transfers that are
all waiting, and a Transfers panel showing rows that are not moving.

Copying many files into one folder does not pay a folder listing each. The
collision check reads the destination through the same freshness window
enumeration uses, and a newly created object is inserted into that cached
listing without refreshing its read time — so a run of uploads costs one listing
per window rather than one per file, while a stale listing still expires on
schedule.

### Upload progress

Uploads have the same invisibility problem as downloads, in the other direction,
and Finder is if anything blinder about it: it writes the file into the domain in
a moment, calls the copy done, and closes its sheet — while the object has not
started moving over USB yet. Measured on a Pixel 6a: `cp` of a 300 KB file
returned in 4 ms, and the extension began the upload 13 seconds later when the
system got round to scheduling it. For a large file the Transfers panel is the only
thing on screen saying the phone has not got it. Transfers therefore carry a
direction and the panel says "Uploading to" or "Downloading from" accordingly;
everything else about the reporting path is shared.

The `NSProgress` returned from `createItem` and `modifyItem` also carries the
byte counts, as the framework requires, and cancelling it aborts the transfer
through the same flag a download uses — libmtp's progress callback is the only
place a blocking C transfer can observe cancellation.

## Prerequisites and signing

- macOS 14 or newer
- Xcode 16 or newer (the project is tested with Xcode 26.6), not only Command Line Tools
- An Apple Development team/certificate able to provision an App Group
No Homebrew, autotools, or network access. libmtp and libusb are vendored as universal dylibs in `Vendor/`, checked in and linked through `Config/NativeDependencies.xcconfig`.

`Scripts/build-native-deps.sh` is the only supported way to regenerate them. It downloads the pinned upstream release tarballs, checks them against pinned SHA-256s, builds each library for arm64 and x86_64 against this project's deployment target, rewrites the install names to `@rpath`, and then verifies architecture, minimum OS, install name, dependency paths, and signature before writing anything to `Vendor/`. Both libraries also ship their license texts, in `Vendor/licenses/`. The pinned versions, checksums, architectures and dylib names it works from live in `Scripts/native-deps-config.sh`.

`Scripts/verify-native-deps.sh` runs those same checks against whatever is currently committed in `Vendor/`, without rebuilding or touching the network. The build script calls it before declaring success, and it is worth running on its own whenever a change touches `Vendor/` -- it catches the drift a build cannot, such as a locally built dylib committed by accident, or a version bumped in `native-deps-config.sh` without regenerating the binaries and the LGPL notice that describes them.

Our libmtp is not stock: the build adds `ptp_mtp_getobjectproplist_generic` to libmtp's export list, which upstream restricts to the `LIBMTP_*` API. `Native/CLibMTP/shim.h` calls it for the bulk property query, and Homebrew's static archive exposed it only because a static archive exposes everything. `Vendor/licenses/NOTICE.txt` records the modification, and the app shows it under the Acknowledgements menu item.

The app embeds both dylibs in `Contents/Frameworks`, signed with the development team on copy. The extension loads that same copy through its `LD_RUNPATH_SEARCH_PATHS`, so nothing is duplicated inside the `.appex`, and library validation accepts them under the hardened runtime.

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
  -INative/CLibMTP -IVendor/include -IVendor/include/libusb-1.0 \
  Native/CLibMTP/Tests/shim_harness.c -o /tmp/shim_harness && /tmp/shim_harness
```

Device events cannot be stubbed at all — which events a responder sends is a
fact about the phone, not about this code — so `event_harness.c` links real
libmtp and needs a real device. It asserts nothing and prints everything: every
event with a timestamp, the watched folder's child count so that "no event" can
be told apart from "nothing changed", and whether an interrupt read was in
flight during each probe. **Quit Mac MTP first**; the extension holds the one
MTP session whenever a domain is mounted.

```sh
clang -g -O1 -Wall \
  -IVendor/include -IVendor/include/libusb-1.0 \
  Native/CLibMTP/Tests/event_harness.c \
  -LVendor/lib -lmtp -lusb-1.0 -Wl,-rpath,"$PWD/Vendor/lib" \
  -o /tmp/event_harness
/tmp/event_harness --folder DCIM/Camera --seconds 120
```

Run it with `--folder` and take a photo to see a capture's event sequence. Run
it *without* `--folder`, so the session lists only the storage root, to
reproduce the observation that a responder announces nothing about a folder this
session has not listed. Add `--selftest` to watch a host-initiated create and
delete produce no events at all. The baseline read it prints is deliberately
labelled warm: resolving the path already listed the folder, so it is not the
four-second cold listing the same folder costs a fresh session.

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

## Watching the device

A photo taken on the phone belongs to no Finder request, so nothing in the
request/response shape of a File Provider extension can surface it. The phone
has to say so itself, and it does: PTP carries events on the interrupt endpoint,
and libmtp 1.1.23 exposes them.

Three of them survive translation into something to act on — `ObjectAdded`,
`ObjectRemoved`, and the two store events. `ObjectInfoChanged` does not: libmtp
maps it to `LIBMTP_EVENT_NONE` and discards its parameter, so an object edited
in place arrives with no subject. Nothing is lost by dropping it, because the
events either side of it already name the folder. A phone charging over USB also
sends a battery-level `DevicePropChanged` (`0x5001`) every half minute or so,
which is ignored.

The **async** API is what makes this affordable. `LIBMTP_Read_Event` blocks
until an event arrives, which on a provider with one serialized queue per device
means holding that queue open indefinitely. `LIBMTP_Read_Event_Async` submits an
interrupt transfer and returns, and `LIBMTP_Handle_Events_Timeout_Completed`
collects it. Measured against a Pixel 6a with a standalone harness:
`LIBMTP_Get_Children` returned in 2–4 ms with an event read in flight, against
4–19 ms warm without one, so an armed read costs the queue nothing. The pump
runs once a second on the deferrable lane with a 1 ms timeout; it submits no USB
traffic of its own, it only lets libusb hand over a transfer that has already
completed.

**Whether a folder has been listed gates the events, but not per session.** The
first observation here was that a session which had listed only the storage root
saw no `ObjectAdded` for a photo taken during it, while one that had listed
`DCIM/Camera` saw the capture immediately — which read as a per-session rule and
was written down as one. A later extension process then received object events
for a folder *it* had never listed, which rules that out: the state belongs to
the device or the USB connection, not to our session, and it most likely amounts
to whether the responder has ever assigned handles for that folder while the
phone has been plugged in.

Not isolated, and the experiment that would settle it is cheap: unplug and
replug the phone, then run `event_harness` **without** `--folder` and take a
photo. Silence would confirm that a never-listed folder is silent; events would
mean the first observation was something else. Either way it costs nothing
practically — the provider can only act on folders it has cached, which are the
ones that have been listed.

A host-initiated change produces nothing at all. Creating and deleting a folder
over MTP moved the storage root's child count from 26 to 27 and back with no
event either way, which is what the spec allows: a responder need not tell an
initiator about the initiator's own work. The provider already knows about those,
so nothing is missing.

### One capture is not one event

What a camera capture actually sends, measured twice on a Pixel 6a:

```text
t+0.0   ObjectAdded    1962      the camera's pending file
t+4.0   ObjectRemoved  1962
t+6.0   ObjectAdded    1963      the republished file, under a new handle
```

The handle churns, which is why nothing here treats a handle as identity.

How far apart those two adds are is not stable, and the obvious explanation for
that turned out to be wrong. A standalone harness polling every 250 ms saw 2.0 s
between them; the extension has recorded 3.99 s, 5.98 s and 6.0 s. That looked
like the extension's own detection latency — its poll shares the one USB queue
with previews and with the folder re-read the first event triggers — so the poll
was moved to the interactive lane, where it waits for nothing but the operation
in flight. **It changed nothing**: 5.98 s against 6.0 s, and the same 4.8 s from
first event to the photo being reported. The gap belongs to the phone, most
likely to its own media processing while it is also serving a folder to Finder,
and the poll was moved back to the lane where work nobody waits on belongs.

That variability, rather than any setting here, is what decides what a capture
costs — which is why the wait is now **behind** the read rather than in front of
it.

A fixed settle window came first and is worth knowing about before anyone
reaches for one again. Holding folders until the events went quiet for three
seconds, then reading, measured 4.8 s from first event to the photo being
reported when the republish landed after the window, and 8.9 s when it landed
inside and the whole capture collapsed into one read — against 7.9 s for no
window at all. One and a half seconds measured **10.5 s**, worse than either,
because the window expired between the two adds and the folder was read twice
with the useless read first. The window could not be tuned, because what it had
to outlast was the phone's timing, and that varies by a factor of three.

So the first event now refreshes immediately, and only a refresh that **found
nothing** waits. A folder whose new object is already enumerable pays no wait at
all; one whose object is not pays the same three seconds it used to, and then
gets exactly one more look.

Measured on a Pixel 6a, from the device's first event to the photo being
reported: **3.1 s** on a freshly connected phone and **1.5 s** warm, against
4.8–8.9 s with the settle window and 7.9 s with nothing at all. The refresh is
armed about a millisecond after the event; the rest is the folder read.

The trailing empty read went away with it, which was not the point but is the
clearest sign the shape is right. Under the window, the republish arrived after
a read that had already found the photo, so it bought nothing. Read immediately
and the first read catches the camera's *pending* file, which the republish then
corrects — the second read reports `1 changed, 1 gone` instead of `0 changed`.
Two reads per capture either way, but both of them now do something.

That retry is also a correctness fix rather than only a speed one, and it is the
part with no measurement behind it because it never showed up in a capture. A
change producing a *single* event — anything that is not a camera republishing
its own file — was previously lost outright if the object was not yet listable
when that one event arrived, because nothing was coming behind it to try again.

**One extra read per report, and the asymmetry is what stops it.** An empty read
is exactly the condition that schedules a retry, so a retry that renewed its own
budget would re-read the folder every few seconds for as long as the phone
stayed plugged in. That loop was written, caught by reading the code back rather
than by anything failing, and is now the reason the decision lives in
`MTPRefreshRetryPolicy` where a test can hold it: a retry reports itself with
the budget already spent. A fresh event renews it; a retry overtaken by a newer
event is abandoned rather than becoming a third read.

Detection granularity was the other half of the delay. The poll ran once a
second, so up to a second of the wait was the tick rather than anything real; it
now runs every 250 ms, matching the standalone harness. The poll submits no USB
traffic — it only lets libusb hand over a transfer that has already completed —
so four wake-ups a second cost about a millisecond each on a lane that is idle
whenever nobody is browsing.

**The retry has never been seen to fire on hardware.** Two captures after the
rewrite produced no retry at all, because Android made the new object listable
before the first read reached it both times — and the earlier runs where a read
did come back empty are not reproducible on demand, since whether the pending
object can be listed varies between captures. What those two runs do establish
is the negative: no retry fired when none was warranted, and nothing looped.
The positive case rests on `MTPRefreshRetryPolicy`'s tests and on the empty
reads observed before the rewrite. If it turns out to be dead code, the single
event it exists for — a change that is not a camera republishing its own file —
is the thing to go looking for before deleting it.

Neither the old numbers nor the new ones count from the shutter. The gap between
pressing it and the first `ObjectAdded` is Android's, it has not been measured
here, and no number in this section should be read as shutter-to-screen.

The republished handle still buys one empty re-read afterwards, about 800 ms on
the lane nothing waits on. Suppressing it would mean treating a repeated
`ObjectAdded` for a handle already in the listing as nothing new — a handle
identity assumption refused everywhere else here, and not worth making for
800 ms behind an already-visible photo.

### Surviving a restart under an open window

macOS restarts a File Provider extension routinely, and a folder can stay open
in Finder across that restart. The new process has an empty listing cache, and
Finder does not re-enumerate because its replica is still current — so a photo
taken in that state reached the extension as an event naming a handle that
matched nothing, and nothing happened. Reported from ordinary use, not found by
testing: every test until then had quit the app first, which removes the domain
and forces a fresh enumeration.

The fix rests on a measurement that contradicts the addressability rule stated
further up. **A responder will describe an object it has just announced, and its
whole parent chain, in a session that has never listed the folder.** Measured on
a Pixel 6a from a session that had listed only the storage root:

```text
depth 0  handle 2019  .pending-1788092941-_PXL_….jpg  parent=27   97 ms
depth 1  handle 27    Camera                          parent=10    7 ms
depth 2  handle 10    DCIM                            parent=0     4 ms
```

So an event whose parent handle matches no cached listing is resolved by asking
the device to name the chain, and `path:00010001/DCIM/Camera` is reconstructed
exactly rather than guessed at. The walk only runs when the cheap handle match
fails, and it is capped at twelve levels.

That alone was not enough. `refreshListing` diffs a fresh read against the
previous listing, and after a restart there is no previous listing — so the read
found the photo and reported nothing changed. It now falls back to the durable
metadata snapshot, which survives the restart and describes exactly what Finder
was shown before this process existed.

Verified against the reproduced failure — extension killed, woken by listing a
*different* folder so `DCIM/Camera` stayed unlisted, `Camera` still open in
Finder: the event resolved to the right folder and the photo was reported 2.6 s
later.

One thing to know before trusting silence here. An earlier run of that same
scenario produced **no events at all** for three minutes across a capture, while
the MTP session was healthy enough to list another folder in 123 ms. It has not
been explained, and it is why the poll now logs a health line once a minute —
`armed`, events seen, arm failures, and the last libmtp return code. A feature
whose failure mode is silence needs to say that it is alive; the process in that
run had no instrumentation, so nothing can be concluded about it now.

### Where the report goes

An event names an object; Finder needs a folder. A removed handle is found in
the listing that discovered it, which costs nothing. A new object is in no
listing yet, so the device is asked for its parent — a responder reports an
object at the top of a storage with parent 0, which is *not* the sentinel that
creating one takes. Folders nobody has browsed resolve to nothing and are
dropped.

Delivery is the working set, the same channel a stale folder's re-read already
uses, so the diffing, batching, and reporting were all in place. The one thing
added is `FolderRemainderQueue.armRefresh`, which merges instead of overwriting:
`arm` is right to overwrite for an enumeration, which has just replaced what
Finder shows, but a device event knows only that the listing is wrong and
nothing about how much of it Finder has been handed. Overwriting there would
strand a large folder part-filled, since the re-read that followed would report
only what the device changed and the withheld items — never news to the device —
would never arrive.

### The reader outlives the backend on purpose

`LIBMTP_Read_Event_Async` takes a bare pointer and holds it until the transfer
completes, and libmtp offers no way to cancel one that is outstanding. macOS
builds more than one extension instance per process — observed here twice, two
backends for the same device inside one PID — so a reader owned by a backend can
be deallocated while its transfer is still armed. The next instance's pump then
completes that transfer into freed memory. That is not theoretical: it crashed
the extension with `EXC_BAD_ACCESS` in `objc_retain` inside the callback, with
`LIBMTP_Read_Event_Cb` directly above it in the trace, and it took the tail of a
folder that was still filling with it.

Readers are therefore held in a process-wide registry keyed by device and never
released, for the same reason and with the same shape as the libmtp handle
registry beside it. The callback itself does nothing but record what arrived: it
runs on whichever thread is inside libusb's event loop, which during a download
is the scheduler thread part-way through a blocking bulk transfer.

## Deliberate Phase 2D limits

The change feed finishes delivering a folder that the first enumeration reported short, delivers the re-read owed by a folder that was served from a listing already out of date (both below), and delivers what the phone changed on its own (see **Watching the device** above). What it still cannot report is a change in a folder that has never been browsed on this Mac: there is no durable snapshot of it to diff a fresh read against, so nothing can be said to have changed. Its first listing reads the device anyway, so the gap costs nothing. A folder browsed before but not since the extension last restarted *is* covered — see **Surviving a restart under an open window**. A sync anchor this build cannot read is reported as expired so Finder re-reads the container instead of being stranded on a listing from an older build.

Changing the identifier format invalidates File Provider's stored identifiers: after upgrading from a build that identified items by object handle, already-browsed folders report missing items until the domain is recreated by reconnecting the phone or using **Reset Finder**. Stale identifiers are rejected rather than resolved, so the failure is a visible error rather than the wrong file.

The fixture rig's working set publishes only the storage roots, matching `LibMTPBackend`. Walking the whole tree there made the rig actively misleading: fileproviderd ingested every item at connect, so a large folder was already in the replica before Finder opened it and appeared fast for a reason no real device shares.

That per-item cost is not something the provider can influence. Measured with the fixture rig at 2000 items, which involves no device at all: 8.83 ms per item as shipped, 8.24 ms when the items carry no size, no dates, and a generic content type, and 8.51 ms with identifiers shortened from paths to a few characters. Two runs of the same build differ by 4%, so none of those differences are real. Raise `FakeMTPBackend.largeFolderItemCount`, rebuild, and launch the app with `--reset-fixtures` to repeat it; the flag recreates the fixture domains, which is what makes a folder cold again without unplugging a phone.

Opening a very large folder for the first time after a connect is dominated by macOS, not by MTP. Measured on a Pixel 6a with a 1916-file camera folder: listing every child handle and reading full metadata for all of them takes about 1.8 seconds, while File Provider then spends roughly 15 ms per item building its local replica, or about 15 more seconds.

That replication cost cannot be avoided, but it does not have to be spent behind an empty window. File Provider commits an `enumerateItems` pass as a unit, so paging it changes nothing about when Finder paints — a folder stays blank until the last page lands. The provider therefore reports the first 100 items and calls `finishEnumerating(upTo: nil)`, which is a deliberate under-report: the folder paints in about a second, and the withheld items follow through the change feed in batches of 250, each batch committing and repainting as it arrives.

The first chunk is five. The reasoning that put it at thirty, and then twenty-five, is below and still holds on its own terms; what changed is that the wait it was buying became the complaint. Twenty-five is what to go back to if a large folder now reads as a flash of a few rows followed by a second wait.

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

What that floor is made of turned out to be partly ours, though not in the way it first looked. Reading a folder used to cost seven USB transactions plus one per child below the cutoff: the shim asked for one property at a time — parent, format, size, filename — and the backend then read three entries back through `LIBMTP_Get_Filemetadata` to confirm the layout. It is now three transactions plus, on a device's first bulk folder only, those same three.

**The transaction count was the wrong thing to attack, and measuring it on a phone is what showed that.** PTP's `GetObjectPropList` takes `0xFFFFFFFF` for "every property", which libmtp passes itself, so one depth-one call should have described a whole folder. On a Pixel 6a it does not. Asked at depth one for a folder that has children it answers `0xA801 INVALID_OBJECT_PROP_CODE` — reproducibly, for `Pictures` and `DCIM/Camera` alike, with or without a group code — while answering the same request at depth zero, and answering it at depth one for `Download`. Whatever separates those, it is not something a provider can rely on.

More to the point, it loses even where it works. `Download` served all-properties in one transaction in 14.9 ms against 5.7 ms for four single-property transactions, because the response carries eleven properties per object where four are wanted. **On this device a transaction costs one to two milliseconds and the payload costs everything else**, so collapsing four transactions into one trades a few milliseconds of overhead for several times the bytes. The attempt was reverted. What it cost while it was in was a failed transaction per folder: 73 ms on the camera folder, and more than the entire read on a small one.

Pricing the individual queries is what the exercise was actually worth. Against `DCIM/Camera`, 1924 children:

| property | time |
| --- | --- |
| `ObjectSize` 0xDC04 | 505–722 ms |
| `DateModified` 0xDC09 | 525–581 ms |
| `ParentObject` 0xDC0B | 63–108 ms |
| `Filename` 0xDC07 | 83–95 ms |
| `ObjectFormat` 0xDC02 | 66 ms |
| `DateCreated` 0xDC08 | unsupported, 96 ms wasted |

Two things fall out of that table. `ParentObject` was pure redundancy — a depth-one list describes the folder itself and sometimes other parents' objects, and the shim was spending a transaction working out which entries were children when `LIBMTP_Get_Children` had already said so. Handing that list in removes the query. And **`ObjectSize` is most of what a folder costs**: 505–722 ms of a 1229 ms read, which is Android stat-ing every file. Nothing here avoids it, but it is where a future attempt belongs rather than at the transaction count. Modification dates are priced by the same table and deliberately not bought: `DateModified` is a fourth transaction at 43% of the whole read, so a bulk-read folder still shows `FileProviderItem`'s placeholder date.

Measured end to end, clean process per reading, three runs:

| folder | children | before | after | |
| --- | --- | --- | --- | --- |
| `DCIM/Camera` | 1924 | 1229 ms | 1024–1074 ms | 1.2× |
| `Pictures/Screenshots` | 148 | 113 ms | 53 ms | 2.1× |
| `Pictures` | 31 | 273 ms | 9.7–14.6 ms | ~23× |
| `wallpapers` | 25 | 330 ms | 8.2–10.7 ms | ~33× |
| `Download` | 17 | 71 ms | 5.6–9.5 ms | ~10× |
| `Books/science` | 13 | 26 ms | 4.7 ms | 5.5× |

The two largest folders were over the old cutoff and already read in bulk; their gain is the dropped `ParentObject` query. Everything below a hundred children was reading metadata one object at a time, and that is where the order of magnitude is. Per-object metadata measured 2 to 29 ms per child on this phone, so the old cutoff of a hundred was charging a 31-item folder a quarter of a second to answer what three transactions answer in ten milliseconds.

That is what moved the cutoff to eight, and the same measurements say eight is still conservative: three transactions cost about 5 ms on the smallest folders tested, against 2 ms per child. It is left there because the first bulk folder on a device also pays verification, which is the other change. That sample tests whether this build reads this libmtp's structure layout — a fact about the process, not about the folder — so it now runs once per device rather than once per folder, and a run where every sampled object had already been deleted is recorded as proving nothing rather than as agreement. At the measured per-object rates those three reads were costing 12 to 87 ms of every folder listing; on `wallpapers` that was 40 ms against an 11.6 ms read.

Then the same build was watched through Finder against the same phone, and the folder that matters took about six seconds to show its first rows. The log says where they went:

```
21:03:04.423  Enumerating path:00010001/DCIM/Camera
21:03:08.491  Listed 1924 child handles in 4068 ms
21:03:09.486  Loaded 1924 items with bulk folder metadata in 994 ms over 3 USB transaction(s)
21:03:09.699  Enumerated 5 stable items for path:00010001/DCIM/Camera in 5276 ms
```

**`LIBMTP_Get_Children` is 4068 ms of that, and the metadata read this section is about is 994 ms.** The standalone benchmark had measured the same call at 8 to 10 ms, and that number was wrong in a way worth naming: the harness walks the tree to find a folder before it measures one, so every timing it took was of a *second* `GetObjectHandles` on a folder Android had already produced. A cold one on 1924 children is four seconds. Nothing above touches it, and no rearrangement of the property queries can, because the child list is what makes the responder produce the folder in the first place.

Watched end to end, cold domain, one folder per row:

| folder | children | enumeration | of which `Get_Children` | metadata | transactions |
| --- | --- | --- | --- | --- | --- |
| storage root | 26 | 125 ms | 86 ms | 27 ms | 3 |
| `Pictures` | 31 | 113 ms | 88 ms | 12 ms | 3 |
| `Download` | 17 | 83 ms | 53 ms | 21 ms | 3 |
| `wallpapers` | 25 | 81 ms | 51 ms | 25 ms | 3 |
| `DCIM` | 4 | 51 ms | 28 ms | 20 ms | per-object |
| `DCIM/Camera` | 1924 | 5276 ms | 4068 ms | 994 ms | 3 |

Two things to read off it. The metadata numbers match the standalone benchmark exactly — `Pictures` at 12 ms against 11.7 ms — so the three-transaction read is doing on a live domain what it did on the bench. And **`Get_Children` is now the majority of every small folder's open**, 51 to 88 ms against metadata's 12 to 27 ms. Further work on the property queries buys nothing there; the floor moved.

The first chunk of five bought nothing visible on the camera folder either, for the same reason: the wait was the device, not replication, and five items handed over at 5276 ms paint no sooner than twenty-five would have. It is not wrong, it is invisible, and the case it was chosen against — a folder whose first paint is dominated by per-item materialization — is not the case a cold large folder actually is.

What all of this points at is the durable per-folder listing named earlier as the only thing that could beat first paint, and half of it now exists: a folder is already served from a listing it has read before, with the re-read owed back through the change feed. Persisting that cache past extension restarts and reconnects is what would let a second visit to a 1924-item folder skip four seconds of `GetObjectHandles` rather than pay it again.

The shim's own bookkeeping was quadratic and had not needed to be: every property is attached to a child looked up by handle, and that lookup was a linear scan. Sorting the children once by handle makes it a binary search. It is a small number next to the table above, which is why it is worth naming as the reason not to reach for it first.

A consequence is that browsed folder contents enter the working set, where previously only storage roots did. That bound exists because publishing everything at connect made fileproviderd ingest tens of thousands of records ahead of interactive requests; streaming 250 at a time after a folder has already painted is a different cost, but it is a departure from that policy rather than an exception the policy anticipated.

An isolated 146-item folder shows the same split — 426 ms of MTP work against 2.2 seconds of replication. That replication cost is repaid on every reconnect because disconnecting removes the domain; keeping domains registered would avoid it at the price of phones lingering in Finder and replicas accumulating per device. Metadata is learned as folders are browsed. Folders use a version-pinned libmtp bulk-property shim; an incompatible device or libmtp falls back to serialized per-object metadata and can therefore remain slow. Disconnecting a phone removes its domain and local File Provider replica, while reconnecting recreates the same stable domain identity. Domain cleanup requires the app process to remain running; closing its window is supported, but explicitly quitting the app also stops USB monitoring. File Provider domains intentionally outlive their containing app, so stopping from Xcode alone does not remove an already registered real-device Location.

MTP allows one session per device and a libmtp device handle is not thread-safe, so every operation for a domain is serialized on a single queue. A large download therefore delays metadata requests queued behind it; cancelling a copy aborts the transfer promptly and a request cancelled while still queued releases its turn without touching USB, but an in-flight transfer cannot run concurrently with an interactive lookup. Where a download's progress is actually visible is covered above, since Finder's copy sheet does not show it.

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
