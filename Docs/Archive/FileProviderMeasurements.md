# Historical File Provider measurements

These findings describe the removed replicated File Provider adapter. They are
retained as history, not guidance for the read-only FSKit implementation.
Current device and cache findings live in [Measurements](../Measurements.md).

## <a id="event-poll-interval"></a>`eventPollInterval` — 0.25 s

How often the device's own events are collected.

Pure detection latency: the poll submits no USB traffic, it only lets libusb
hand over an interrupt transfer that has already completed, and it costs about a
millisecond of the lane. At one second it was adding up to a second of delay to
a photo appearing for no reason but the tick, so it matches the standalone
harness instead, which ran at this rate against the same phone with nothing to
show for it either way. Four wake-ups a second on a lane that is idle whenever
nobody is browsing.

## <a id="event-retry-delay"></a>`eventRetryDelay` — 3 s

How long to wait before re-reading a folder whose device-driven re-read found
nothing.

A new object is not enumerable the instant the device announces it. Measured on
a Pixel 6a, a capture sends `ObjectAdded` for the camera's pending file,
withdraws it, and adds the republished one two to six seconds later; a folder
read on the first of those reports nothing changed, because the object it is
about cannot be listed yet.

**A fixed settle window in front of every refresh was tried first**, and is worth
knowing about before anyone reaches for one again. Three seconds measured 4.8 s
from first event to the photo being reported when the republish landed after the
window and 8.9 s when it landed inside, against 7.9 s for no window at all. One
and a half seconds measured 10.5 s — worse than either — because the window
expired between the two adds and the folder was read twice with the useless read
first. The window could not be tuned because what it had to outlast was the
phone's timing, which varies by a factor of three.

So the wait moved *behind* the read instead of in front of it. The first event
refreshes immediately, and only a refresh that found nothing waits. The case
where the object is already enumerable pays no wait at all, and the case where
it is not pays the same wait as before.

It is also a correctness fix rather than only a speed one. A change that
produces a single event — anything that is not a camera republishing its own
file — used to be lost outright if the object was not yet listable when that one
event arrived, because nothing was coming behind it to try again.

## <a id="maximum-attributed-additions"></a>`maximumAttributedAdditions` — 32

The most additions attributed to folders one at a time before the batch is
treated as too large to itemise.

Attribution asks the device where each new object went, one round trip each, and
it happens inside the same queue slot as the poll. A burst would otherwise hold
that slot for as long as it took to itemise, ahead of the previews sharing the
lane. Past this it is both cheaper and more useful to re-read every cached
folder, which is what a burst means anyway.

## <a id="event-poll-lane"></a>The event poll runs in the deferrable lane

Tested rather than assumed. A capture's two `ObjectAdded` events are 2.0 s apart
measured by a standalone harness and 6.0 s apart as seen from the extension,
which looked like the poll waiting behind the previews and re-reads that share
its lane. Moving it to the interactive lane changed neither number: 5.98 s
against 6.0 s, and 4.8 s from first event to the photo being reported either
way. The gap is the phone's — most likely its own media processing under the
load of serving a folder — so the interactive lane bought nothing, and the poll
stays where work nobody is waiting on belongs.

---

## <a id="handing-a-folder-to-finder"></a>Handing a folder to Finder

Three constants describe different stages and should not be collapsed into one
"batch size":

| stage | current value | effect |
| --- | ---: | --- |
| `firstChunkSize` | 5 | Initial enumeration of a large folder |
| `completeFolderLimit` | 100 | Folders at or below this size arrive in one pass |
| `changeBatchSize` | 100 | Later working-set batches that fill a large folder |

### <a id="first-chunk-size"></a>`firstChunkSize` — 5 items

How many items a folder's first enumeration reports before it claims to have
finished, for a folder too large to report whole.

This is bought entirely in blank window: an item in the first pass is charged at
materialization priority, roughly 50 ms each mid-fill against roughly 3 ms for
the same item arriving later as a change. Twenty-five was a second of blank
window, chosen so that a large folder's first step held about what a whole small
folder does and a person therefore learned one length of wait. That trade was
made before anyone complained about the wait, and it lost when they did. Five is
a quarter of a second.

**Twenty-five is what to return to** if opening a large folder now reads as a
flash of a few rows followed by a second wait, rather than as fast.

### <a id="complete-folder-limit"></a>`completeFolderLimit` — 100 items

The largest folder still reported complete by its first enumeration, never
touching the change feed.

Deliberately *not* lowered alongside the first chunk. Splitting a folder this
size is a measured regression rather than a smaller wait: a 26-entry storage
root reported short showed its first rows and then sat for two to three seconds,
and that gap is Finder redrawing for the second commit rather than anything the
provider spent. A folder that fits arrives whole in one commit and never pays
it.

### <a id="change-batch-size"></a>`changeBatchSize` — 100 items

How many withheld items each working-set change pass delivers after the first
enumeration.

This was originally 250, which produced visible one-second steps and read as
chugging. Thirty was then tried to make each step resemble the initial pass, but
Finder coalesced those smaller deliveries into the same repaint windows while
the provider paid many more round trips. Captures with batches of 1–5 inside
300 ms drew once; batches of 100 roughly every 460 ms produced about two visible
updates across a 1,918-item fill; batches of 250 roughly every 1,050 ms painted
each step. The repaint boundary belongs to Finder and is close to one second.

One hundred is therefore the current compromise: smaller batches do not make
the folder visibly grow more often, while larger batches make each visible step
coarser. This value is independent of the five-item initial enumeration and the
100-item complete-folder cutoff.

## <a id="thumbnail-backoff"></a>Thumbnail back-off, and why one preview settles it

libmtp reports "this object has no embedded preview" and "the request failed"
the same way, so a phone that is locked or whose session is contended produces a
run of misses indistinguishable from a responder that cannot do thumbnails at
all — observed on a Pixel 6a that had been serving them ten at a time, backed
off after a burst of session failures, which took every icon in view generic for
a minute. Finder caches a reported absence, so they stayed generic well after
the minute was up.

One preview settles that the responder implements the request, and after that no
run of misses is allowed to withdraw previews again.

## <a id="thumbnail-first-contact"></a>Thumbnail first contact — 30 s, 60 misses

`hasProvidedPreview` can only protect a device *after* it has answered, which
leaves the one moment it is least able to: the seconds right after connect,
while the phone is still waking, locked, or busy with the listing of the folder
someone just opened. Eight misses there disabled previews for the whole session,
and because nothing had succeeded, every expiry re-armed on the next eight.
Misses inside this window are held to a much higher bar instead.

The run of misses that started during first contact must not be carried past the
window and spent against the ordinary threshold. Letting them through made the
grace period a delay rather than a higher bar: the count arrived already over
the smaller limit, and the first miss after the window closed backed the device
off on its own.

## <a id="previewable-extensions"></a>Which misses count as evidence

Only a miss on something that should have had a preview says anything about the
responder. Counting the rest is what let one folder of PDFs disable previews for
the whole device. The extension list does not decide what gets *asked* — an
unlisted format is still tried once, because guessing wrong there would silently
cost real thumbnails — so an incomplete list is safe.

---

## <a id="usb-lanes"></a>Why the USB queue has two lanes

Finder asks for thumbnails a screenful at a time and each costs about 13 ms, so
a folder opened while a previous folder's previews were still draining waited
behind every one of them before its own child list started. That wait was
proportional to however many previews happened to be outstanding. With lanes it
is one operation, because a blocking libmtp call cannot be preempted once it has
started — the backlog is what lanes remove, not the call in front of it.

## <a id="stale-listings-are-backdated"></a>A stale folder is backdated, never dropped

Dropping the listing would also drop the handles it discovered, and a fill
part-way through that folder reads its batches out of exactly that snapshot — so
removing it mid-fill would re-read the device underneath a fill and renumber the
offsets it is working through.

## <a id="debt-is-armed-by-the-enumeration"></a>Both halves of a folder's debt are armed together

A folder can owe two things at once: items its first pass deliberately withheld,
and a re-read because the listing it was served from was already stale. They are
reported together, by the enumeration, because that enumeration has just
replaced what Finder is showing and is the only authority on both halves.

Routing staleness through the device change feed instead was considered and
rejected: `arm` overwrites deliberately, so an `armRefresh` arriving first would
be dropped by the `arm` that followed, and making `arm` merge would break the
reason it overwrites. A device event is *not* an authority on how much of a
folder Finder has been handed, which is why `armRefresh` exists separately and
preserves any `resumeAt` already recorded.

## <a id="working-set-is-roots-only"></a>The working set is deliberately just the storage roots

Publishing every browsed object there makes `fileproviderd` ingest tens of
thousands of records before it services an interactive Finder folder request. It
also made the fixtures useless for measuring folder browsing: every item was
already in the replica before Finder ever opened the folder, so a large folder
appeared fast for a reason no real device shares.

## <a id="finder-location-name"></a>Why a hidden placeholder domain exists

Finder labels a provider's Location with the containing app's name alone while
that provider owns a single domain, and only composes `Mac MTP - Pixel 6a` once
it owns two or more. Measured on macOS 15: with one visible domain Finder shows
`Mac MTP`, and adding a second changes the same entry to `Mac MTP - Pixel`. The
rule is not documented, so if a future macOS stops honouring it the Location
falls back to the app's name rather than breaking.

## Historical freshness and first-paint ordering

How long a folder read stays good enough to answer a fresh enumeration without
owing the device a re-read. Only a complete generation qualifies: a listing
known to be missing objects is kept for the handles it did find and re-read on
the next enumeration. Measured on the folder above, that re-read is six metadata
requests rather than nought.

Opening one folder makes Finder start several enumerations seconds apart, and
re-reading for each cost about 800 ms per pass on a 3810-item folder — work that
then delayed thumbnails behind it on the single USB queue. A window collapses
that burst into one read while still picking up photos taken during a long
connection.

What this no longer decides is whether anyone waits. A folder past the window is
still served from what was already read, and the re-read is owed back through
the change feed, so the window now sets how out of date a folder may be before
USB is spent correcting it rather than how often opening one blocks. Twenty
seconds made a browsing session re-read the same folders over and over for that
reason; a minute is the same trade priced for what it now buys.

## <a id="hidden-entries-sort-last"></a>Hidden entries sort last

A chunk is sized in items but paid out in rows. A 26-entry storage root sorted
by name alone begins `.$Trash$`, `.mixplorer`, `.recycle`, `.trash-storage`,
`Alarms`, so a chunk of five bought one visible folder and the window then
looked stalled until the rest arrived. Hidden entries cluster at exactly the
start of a name sort and exactly in the storage roots where this matters, so
they go last: the first chunk then buys visible rows for the same replication
cost, and the hidden ones arrive at the end of the fill where nothing is waiting
on them.

---
