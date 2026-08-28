> **Archived phase brief.** This document describes the original fake-device,
> read-only proof of concept. It is retained for historical context and is not
> the current project plan. See the repository [README](../../README.md) for
> current behavior.

We are building **mac-mtp**, a macOS app that exposes an Android MTP device inside Finder.

We previously prototyped this as:

Android → libmtp → macFUSE using its FSKit backend → Finder

We now want to investigate a different architecture:

Android → libmtp → macOS File Provider extension → Finder

The important design constraint is that **MTP is not a POSIX filesystem**. It is fundamentally object-oriented: files/folders have storage IDs, object IDs, parent IDs, metadata, and content-transfer operations.

Therefore, do NOT try to recreate a mounted POSIX filesystem yet.

## Goal of this task

Build the smallest possible **macOS File Provider proof of concept** that proves we can represent an MTP-like hierarchy in Finder.

Do not integrate libmtp yet.

Use a hardcoded fake device tree first.

The prototype hierarchy should look like:

mac-mtp
└── Pixel
└── Internal Storage
├── DCIM
│   └── Camera
│       ├── IMG_0001.jpg
│       └── IMG_0002.jpg
└── Download
└── hello.txt

The fake files can contain generated/test data.

## Phase 1 requirements

Create a macOS app + **Replicated File Provider extension** using Apple's FileProvider framework.

The host app should register an `NSFileProviderDomain`.

Use something equivalent to:

```swift
NSFileProviderDomain(
    identifier: ...,
    displayName: "Pixel"
)
```

and register it through `NSFileProviderManager`.

The File Provider extension must implement enough functionality for Finder to:

1. Show the provider in Finder.
2. Show the fake directory hierarchy.
3. Enumerate immediate children of folders.
4. Display correct filenames and folder/file types.
5. Open/read `hello.txt`.
6. Open/read at least one fake JPEG.
7. Handle repeated enumeration without creating duplicate items.

Do not implement uploads, deletes, renames, libmtp, USB monitoring, caching strategy, or background synchronization yet.

## Data model

Even though the data is fake, model items as if they came from MTP.

For example:

```swift
struct MTPItem {
    let objectID: UInt32
    let storageID: UInt32
    let parentObjectID: UInt32?
    let name: String
    let kind: MTPItemKind
    let size: UInt64?
}
```

Use stable File Provider item identifiers derived from MTP-style identifiers rather than filesystem paths.

For example conceptually:

```text
storage:00010001
object:42
object:57
```

Do not use `/DCIM/Camera/foo.jpg` as the authoritative identity of an item.

Paths are presentation only.

## Architecture

Separate the code into layers so the fake backend can later be replaced with libmtp.

Something like:

```text
Finder
  ↓
File Provider extension
  ↓
MTPBackend protocol
  ↓
FakeMTPBackend        ← current implementation
  ↓
LibMTPBackend         ← future implementation
```

Define a backend abstraction similar to:

```swift
protocol MTPBackend {
    func rootItems() async throws -> [MTPItem]
    func children(of itemID: MTPItemID) async throws -> [MTPItem]
    func item(for id: MTPItemID) async throws -> MTPItem
    func fetchContents(of id: MTPItemID, to destination: URL) async throws
}
```

Adjust the exact API if FileProvider's lifecycle requires something different.

## Important File Provider behavior

Use Apple's **Replicated File Provider** architecture.

The OS should manage local materialized copies.

When Finder requests the contents of a fake remote file, the extension should provide the contents to File Provider rather than pretending the remote device supports arbitrary POSIX reads.

Design this with eventual MTP semantics in mind:

* enumeration maps naturally to querying child MTP objects
* item identifiers map naturally to MTP object IDs
* content fetching maps naturally to downloading an MTP object
* future file creation maps to uploading a complete object
* future delete maps to deleting an object
* future move/rename maps to the corresponding MTP operation where supported

## Deliverables

Work directly in the existing repository if appropriate.

First inspect the existing project before modifying anything.

Then:

1. Explain the proposed Xcode target/project structure.
2. Implement the minimal host app.
3. Implement the File Provider extension.
4. Implement `FakeMTPBackend`.
5. Register one File Provider domain named `Pixel`.
6. Make the fake hierarchy visible and browsable in Finder.
7. Make `hello.txt` and the sample JPEG materializable/openable.
8. Add useful logging around:

   * domain registration
   * extension initialization
   * enumeration
   * item lookup
   * content fetch
9. Document exactly how to build and run the prototype.
10. Document how to remove/reset the File Provider domain during development.

## Constraints

* Swift 6.
* macOS only.
* Prefer modern async/await APIs where sensible.
* Do not introduce third-party dependencies.
* Do not use macFUSE in this prototype.
* Do not use FSKit in this prototype.
* Do not integrate libmtp yet.
* Keep the backend abstraction independent from FileProvider where practical.
* Do not overengineer.
* The sole objective is to prove that an MTP-shaped object hierarchy can be surfaced cleanly through Finder using File Provider.

## Before coding

Inspect Apple's current FileProvider APIs and the existing repository.

If any assumption in this prompt is incompatible with current macOS File Provider behavior, explicitly call it out and adapt the implementation rather than forcing the requested architecture.

In particular, verify:

* how File Provider domains appear in Finder on current macOS;
* which File Provider extension APIs should be used for a replicated provider;
* how enumeration and materialization work;
* required entitlements/capabilities;
* whether the provider can represent our fake hierarchy without cloud-server infrastructure.

Then implement the smallest working vertical slice.

Success means:

> I can run mac-mtp, open Finder, browse Pixel → Internal Storage → Download, double-click `hello.txt`, and read its contents.

Do not proceed to libmtp until this works.
