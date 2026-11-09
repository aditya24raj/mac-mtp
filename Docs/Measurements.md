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

The distinction is `MTPListingCoverage`, and only `complete` earns a durable
snapshot flush.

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

## <a id="metadata-snapshot-shape"></a>The snapshot stores only what an identifier cannot supply

`storageID`, `parentID` and `name` are all recoverable from the item's
identifier, and the parent was a second full path string on every record, so
storing them again roughly doubled both the file and the decode that blocks a
cold open. Measured on a 9,034-item snapshot: 1,929 KB against 891 KB, and the
decode-and-index that runs in the extension's initializer fell by about a
quarter. The keys are single letters because they repeat once per item.

## <a id="identifier-parsing"></a>Identifier parsing, and one fast path that stayed

The wire form of an identifier is parsed once per item while the durable
snapshot is decoded, which is the first thing the extension does when macOS
builds it for a folder someone just opened.

A hand-rolled UTF-8 hex parser and a character-by-character percent codec used
to live here. Measured in a standalone release harness over a 20,000-item
snapshot of camera-folder paths: parsing the identifiers alone went from 54 ms
to 29 ms, while decoding and indexing the whole snapshot went from 160 ms to
127 ms — JSONDecoder dominates the path either way. Both were replaced with
plain Swift, which measured as a wash in a standalone benchmark at both `-Onone`
and `-O`.

One fast path did stay, because removing it was **not** a wash: `encode` bails
out before touching `replacingOccurrences`, which bridges through NSString
whether or not it finds anything. Without that bail-out, writing a 20,000-item
snapshot in a debug build cost about 300 ms more.

Beware when measuring this: `ReadPerformanceTests.testFullSnapshotDecodeIsTheFixedCostOfACodeOpen`
builds and *writes* its snapshot in setup, so an encode regression shows up in
that test's wall-clock duration as though it were a decode regression.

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
`DCIM`, then `Camera` makes every one of them succeed. The durable metadata
snapshot is what makes this reachable, since it answers lookups without touching
USB and so lets FSKit ask to open a file whose folder this process never
listed — exactly what happens after a reconnect or an extension relaunch.

## <a id="shared-folder-reads"></a>Overlapping enumerations share one read

Finder issues overlapping enumerations of the same folder, and each used to run
its own listing and bulk query. Measured on a 1916-item folder: three concurrent
reads of the same contents.

## USB serialization

All sessions share one serial DispatchQueue. The read-only backend has no
preview lane or background USB work to prioritize. Queued operations check
cancellation and session invalidation before accessing a handle; physical
disconnect also discards the handle on that queue before later reconnect work.
