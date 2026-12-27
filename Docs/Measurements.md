# Read-only FSKit backend measurements

All figures are from a Pixel 6a over USB unless stated otherwise. The code and
`MacMTPCore/MTP/MTPTuning.swift` define current behavior and constants.
Historical File Provider batching, thumbnails, event polling, priority lanes,
and domain guidance is in [the archive](Archive/FileProviderMeasurements.md).

## <a id="bulk-folder-threshold"></a>`bulkFolderThreshold` — 8 children

The smallest folder read with one bulk property query rather than one metadata
request per child.

Per-object metadata costs a USB transaction per child on the one serialized
queue, so the crossover is wherever the bulk read's fixed cost stops being worth
avoiding. That fixed cost is now a single transaction — the shim asks for every
property at once, and layout verification happens once per device rather than
once per folder — which puts the crossover at two or three children rather than
the hundred this was set to when a bulk read cost seven transactions. Eight
leaves room for the verification a device's first bulk folder still pays.

## <a id="bulk-missing-tolerance"></a>`bulkMissingToleranceFloor` — 100 children

The folder size above which a bulk result may be a few objects short and still
be trusted. Below it, re-reading the folder per object is cheap enough that
nothing has to be assumed.

## <a id="incomplete-folder-reads"></a>An unfinished folder read is refused, not served short

A folder read can fail to account for objects the device reported, and what to
do about it depends on whether the size of the omission is known.

Measured on a Pixel 6a against `DCIM`, five entries, with
`LIBMTP_Get_Filemetadata` interposed so chosen child handles never answer:

- Three consecutive handles failing, which is what makes the per-object read
  give up: the backend used to serve the folder as **empty** — nought of five
  entries, `Camera` and its 2037 items among them — and report success. A read
  that stopped early has no idea how many objects it never asked about, so the
  fragment is refused with `EIO` instead. Finder shows an error and retries,
  which is recoverable; an empty folder that reads successfully is not.
- One handle failing every time: four of five entries are served. There is no
  name to show for the fifth, so refusing the folder would hide the four that
  did read in exchange for one that cannot be shown either way.
- Two handles failing once each, which is what a deleted or half-written object
  looks like: the retry pass recovers both and the folder is complete. One round
  trip per failed handle is what keeps an ordinary hiccup off the screen.

The distinction is `MTPListingCoverage`, and only `complete` satisfies the
freshness shortcut on subsequent enumerations.

## <a id="first-access-after-attach"></a>The first folder read after attaching costs several times the rest

Pixel 6a, the 2037-item camera folder, read through the bulk path in a fresh
process: 4986 ms on the first read after the cable went in, then 786 ms and
952 ms on later runs against the same phone. Nothing in this build differs
between those reads — the phone's own media index is cold for the first one.

Worth knowing before reading a single timing as a regression, and before
comparing any number here against a first read.

## <a id="listing-freshness-window"></a>`listingFreshnessWindow` — 60 s

A complete in-memory listing can satisfy enumerations for 60 seconds. Older
listings are refreshed before FSKit returns them; overlapping requests share
one read. Incomplete listings never satisfy an enumeration's freshness check.
Their handles remain available for resolution while a new listing is read.

Measured under the former File Provider adapter, repeated enumerations cost
about 800 ms per pass on a 3810-item folder. The minute-long window avoids that
repeated USB work. The old asynchronous change-feed behavior is archived;
FSKit waits for a complete listing when a refresh is needed.

## <a id="hidden-entries-sort-last"></a>Hidden entries sort last

Visible names precede dot-prefixed entries, with normal name ordering within
each group. This ordering remains in complete FSKit listings. It originated
with File Provider first-paint measurements; the former chunking rationale is
retained in the archive and does not imply batched FSKit enumeration.

## <a id="metadata-snapshot-shape"></a>Disk metadata snapshots were removed

The former File Provider adapter persisted item metadata to JSON on disk so a
relaunched process could answer cold `item(for:)` requests. Under FSKit, both
`lookupItem` and `enumerateDirectory` go through `MTPFolderCache` (in-memory)
or USB, so the disk snapshot avoided no USB work while adding cold-mount decode
latency (~73 ms JSON decode and ~273 ms total `loadResource` → `activateVolume`
overhead on a 19,157-item Pixel 9a snapshot; see `Docs/CleanupValidation.md`).
`MTPMetadataCache` is now in-memory only.

Historical snapshot-shape measurement (before removal): storing only fields the
identifier cannot supply shrunk a 9,034-item snapshot from 1,929 KB to 891 KB
and cut its decode-and-index time by about a quarter.

## <a id="identifier-parsing"></a>Identifier parsing, and one fast path that stayed

`MTPItemID` keeps plain-Swift UTF-8 hex parsing for the storage prefix and a
fast UTF-8 scan in `encode`/`decode` that bails out before bridging through
`NSString` (`replacingOccurrences`) when a component contains neither `%` nor
`/`. Historical standalone measurements over 20,000 camera-folder identifiers
(from when identifiers were serialized to disk snapshots) showed UTF-8 bail-out
avoiding ~300 ms of debug-build bridging overhead.

## <a id="libmtp-handle"></a>The libmtp handle is never released

`LIBMTP_Release_Device` followed by a reopen inside the same process yields a
handle that accepts commands but fails every metadata, thumbnail, and content
request. Measured on a Pixel 6a: the first session succeeds and every session
after a release fails, whether or not the raw device list is re-detected.

So the handle is opened once and lives as long as the process. Because the
backend used to close its handle after any failed operation, a single transient
error left the whole extension unable to read anything until the system happened
to relaunch it.

## <a id="handles-renumber"></a>Object handles renumber, so identity is the path

Observed on a Pixel 6a inside a single connection: `DCIM/Camera` moved from
handle 27 to 4804, and handle 27 was reassigned to a different folder. A cached
handle can therefore resolve to the *wrong* object rather than merely a missing
one. FSKit item identifiers must stay stable while mounted, which
handle-derived identifiers cannot promise.

## <a id="parent-must-be-listed"></a>An object is only addressable after its parent has been listed

Measured on a Pixel 6a: from a fresh session that listed only the storage root,
requesting metadata, a thumbnail, or content for a photo in `DCIM/Camera` fails
on all three, and listing that folder fails too; walking the storage root, then
`DCIM`, then `Camera` makes every one of them succeed. That is why handle
resolution walks down from the storage root through `MTPFolderCache`.

## <a id="shared-folder-reads"></a>Overlapping enumerations share one read

Finder issues overlapping enumerations of the same folder, and each used to run
its own listing and bulk query. Measured on a 1916-item folder: three concurrent
reads of the same contents.

## <a id="ranged-reads"></a>Ranged reads

Pixel 6a through the installed FSKit mount, 2026-12-26, one run each. "Before"
checks the handle ahead of every range and serves USB work in arrival order.
"After" reuses recent checks and serves folder work first:

| Case | Before | After |
|---|---|---|
| Sequential, 256 MB, 1 MB `pread` (two passes) | 23.0, 20.2 MB/s | 22.7, 21.3 MB/s |
| Sequential, 256 MB, 4 MB `pread` | 20.3 MB/s | 21.6 MB/s |
| Random 4 KB `pread`, uncached | 10.3 ms median | 8.6 ms median |
| 24 camera photos read in full, 102 MB | 5.7 s | 5.0 s |
| Open a small folder, idle | 18 ms median | 5 ms median |
| Open a small folder during one sequential read | 1155 ms median | 86 ms median |

Only the last row is a clear change; one run cannot separate the others from
noise. Copy speed is bounded by the transfer: a 1 MB range takes a median 42 ms
in `LIBMTP_GetPartialObject`, about 24 MB/s. A folder opened during a copy still
waits for the range already in flight, about 40 ms per listing step.

826 of 862 benchmark reads reused a check. An earlier version that made the
check in its own queue turn reused only 199 of 1033: macOS queues many ranges of
a file together, so they all missed at once, and each check waited until its
result was nearly too old to use. The check now shares a queue turn with its
read. 32 files (photos and downloads) hashed the same on both versions.

When repeating the folder rows, wait out `listingFreshnessWindow` and confirm
the `Listed` log lines. A run inside the window reported 2 ms from the cache.

`handleTrustWindow` is one second. It is chosen, not measured: long enough to
cover many ranges of a sequential copy, short because Android can reassign a
handle mid-connection and a range read from the wrong object could go unnoticed.

Each range logs `reused`, `verify`, `wait` and `usb` at debug level under the
`fetch` category.

## <a id="usb-serialization"></a>USB serialization

All sessions share one serial queue, `MTPWorkQueue`. Nothing running is
interrupted, but folder work starts ahead of file reads that are still waiting,
because in arrival order a small folder took 1155 ms to open during a copy
against 18 ms idle (see [ranged reads](#ranged-reads)). A listing is several
operations, so a read can still run between them.

`folderOperationsPerWaitingRead` is 8: after that many folder operations in a
row, one waiting read runs, so an indexer walking the phone cannot stall a copy.
It is chosen, not measured.

Queued operations check cancellation and session invalidation before accessing
a handle. Physical disconnect discards the handle in the same lane as connects,
so it still happens before later reconnect work.
