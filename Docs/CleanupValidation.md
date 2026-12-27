# Focused cleanup validation — 2026-11-09

## Baseline

The initial unsigned build failed because the Xcode source lists omitted
`MTPUSBScheduler.swift`, while the device session, backend, and performance tests
referenced it. The existing project and scheme settings were left intact.

To establish a scheduling baseline without editing those settings, the original
scheduler source was temporarily included in the session and performance test
source files. Those temporary additions were restored afterward. This run passed
42 tests before the scheduler simplification (after the first unused-API deletions).
The first sandboxed attempt also hit Swift macro plugin restrictions; the successful
run used the normal unsandboxed Xcode toolchain.

## After cleanup

The same unsigned build and test command now succeeds without any source-list
workaround:

```sh
xcodebuild -project MacMTP.xcodeproj -scheme MacMTP \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/cleanup-baseline CODE_SIGNING_ALLOWED=NO test
```

40 tests passed. The two removed tests exercised the deleted priority-lane
implementation. The remaining suite covers disconnect cancellation and handle
invalidation through the fixture backend, simultaneous device mounts, shared
connections, failed mount retry, complete listing coverage, stable identity,
read-only rejection, ranged reads, and metadata persistence.

The production queue remains process-wide. Connection, reads, and handle discard
use that same serial queue. `perform` retains its task cancellation flag,
pre-operation invalidation check, and post-operation invalidation check.
This is a code-path review; fixture tests do not exercise real USB scheduling.

The privileged helper also passed Swift 6 type checking for arm64/macOS 26.4.
Remaining shell scripts passed `bash -n`, and `git diff --check` passed.

## Live device check — 2026-11-09

A Pixel 6a was connected after the automated checks. The initially mounted
volume was read-only. Its running FSKit process came from an older Xcode
DerivedData copy, not the newly built cleanup source.

Observed on that existing build:

- Storage listing: 19 entries in 0.003 s.
- DCIM listing: 1 entry in 0.017 s.
- Camera listing: 3,052 entries in 5.933 s.
- A 1,062,599-byte file copied to a temporary local file with matching SHA-256.
  Reads at the beginning, middle, end, and EOF matched the full-file bytes.
  The combined copy/read check took 0.143 s. Temporary local copies were removed.
- Two host app instances were running: the installed app and an older Xcode
  development app. Unmount initially appeared to complete but a mount remained.
  After stopping the duplicate development app, app-driven unmount removed both
  the kernel mount and the private carrier disk. App-driven mounting then succeeded.

These times are observations, not controlled performance comparisons; filesystem
and device caches were not cleared. No independent on-phone manifest was available
to establish listing completeness or compare content against an external source.

The cleaned-up source produced a signed universal app/helper installer at
`.build/dist/MacMTP-with-helper.pkg`. After explicit user approval, the standard
macOS Installer completed successfully. SHA-256 of the installed extension
matched the packaged Release build. The previous development extension process
was retired while unmounted. Process inspection confirmed the new app and FSKit
extension both ran from `/Applications/Mac MTP.app`, and PlugInKit listed the
installed extension as the enabled Mac MTP module.

Observed on the cleaned-up build:

- Storage: 19 entries in 0.042 s; DCIM: 1 entry in 0.022 s;
  Camera: 3,052 entries in 5.305 s.
- A 1,062,599-byte file copied with matching SHA-256. Beginning, middle, end,
  and EOF reads matched the complete file; combined check: 0.142 s.
- Beginning, middle, and end 64 KiB reads in a 3,380,064,455-byte video returned
  the expected byte counts and matched on repeated reads; combined check: 0.215 s.
- App-driven unmount removed the kernel mount, mount path, and carrier attachment.
  App-driven remount succeeded.

These runs establish successful behavior on one phone; they do not isolate queue
performance or metadata persistence costs. No files on the phone were modified.

Physical disconnect was then tested during a sustained uncached read loop on
the large video. `F_NOCACHE` succeeded. After 437 successful 1 MiB reads, an
in-flight read failed with `EIO` and the reader exited without hanging. USB
removal was detected about 0.17 s after that failure. The mount still existed
at the immediate detection sample, but subsequent inspection confirmed the
kernel mount and mount path disappeared; the app showed no connected device.
This observed error applies to an in-flight POSIX read, not a later FSKit callback.

After physical reconnect, the app automatically mounted the Pixel 6a read-only.
The camera listing again returned 3,052 entries (2.460 s), and beginning, middle,
and end reads of the same large video succeeded with matching repeated bytes
(0.074 s). The device was left mounted for the user.

Live mount, nested browsing, copy/hash/ranged reads, unmount/remount, physical
unplug during reads, teardown, and reconnect recovery passed on the cleaned-up
build with this phone. Only the one Pixel 6a was available; simultaneous-device
behavior remains covered by the automated tests, not this live run.

## Release workflow validation — 2026-11-09

The installer script now verifies Vendor, generates the library source archive
and checksum beside the selected installer output, and validates those source
files before building the signed app/helper package. The generated Notice shown
in Acknowledgements explains how to obtain and use the companion source files.

Validation passed:

- Shell syntax checks and ordinary dependency verification.
- Source packaging and release verification with spaces in the output path.
- Negative checks: absent archive, absent checksum, incorrect checksum,
  unreadable archive with a matching checksum, incomplete archive with a matching
  checksum, and an unknown command-line option all returned nonzero.
- The complete signed universal installer build produced the `.pkg`, source
  `.tar.gz`, and `.sha256` together in `.build/dist/`.
- The actual installer was expanded and inspected: the app and helper signatures
  verified, the Notice matched the regenerated source, and the launch daemon and
  postinstall script were present. Release source contents and patches passed
  verification. Signature checks used system trust services outside the sandbox.

The rebuilt installer has not been reinstalled or published by this step.

## Two phones together — 2026-12-26

A Pixel 6a and a Pixel 9a were mounted at the same time by the installed build
of `77015b6`, each on its own USB controller. All reads bypassed the Mac's file
cache where macOS allowed it (`F_NOCACHE`).

| Check | Pixel 6a | Pixel 9a |
|---|---|---|
| Large-file read alone | 21.5 MB/s | 19.3 MB/s |
| Same, both phones reading | 22.5 MB/s | 20.9 MB/s |
| Unread range, both phones reading | 22.2 MB/s | 20.0 MB/s |
| 4 KB read from a new file, idle (median) | 14 ms | 51 ms |
| Same, other phone streaming (median) | 40 ms | 51 ms |

- Folder listings worked on both; the largest was 1,568 items on the Pixel 9a.
- Large ranges and 15 small files per phone hashed the same when read together
  and one phone at a time. There were no read errors.
- The 6a's slower small reads while the 9a streamed are one run of 12 files and
  were not investigated.
- Each volume was served by its own `MacMTPFSKit` process, not one shared
  process. A third, older process was still running with no volume device open.
- `diskutil unmount` of the 9a was refused, and both volumes stayed mounted.

Not covered: unmounting or unplugging one phone while the other is reading,
and two phones sharing one hub.

## Unmount, extension processes, and disk metadata persistence — 2026-12-27

Investigated the 2026-12-26 findings on macOS 27.0.1 (build 26A434) with the
Pixel 6a connected on the installed build of `77015b6`.

### Extension process lifecycle

- `fskitd` spawns one `MacMTPFSKit` process per mounted `FSUnaryFileSystem`
  volume (each with a random instance UUID) and terminates it via RunningBoard
  when the volume unmounts.
- `fskitd` separately keeps one resident probe process with sentinel UUID
  `00000000-0000-0000-0000-000000000001` that handles `probeResource` without
  opening any volume device. That was the third, idle process observed on
  2026-12-26.
- Because `MTPFileSystem` does not conform to
  `FSManageableResourceMaintenanceOperations`, `diskarbitrationd`'s initial
  `checkResource` probe fails with `NSPOSIXErrorDomain` code 45 (`ENOTSUP`)
  after loading the carrier in a temporary extension process. The mount helper
  then falls back to `/sbin/mount -F -t macmtp -o rdonly`, which spawns the
  active volume process.

### Unmount refusal (`diskutil unmount`)

- `diskutil unmount` reproduced immediately before and after browsing
  (`Volume Mac MTP on disk6 failed to unmount`, exit 1).
- `diskutil info disk6` reported `File System: None` and `storagekitd`
  classified the carrier as `kSKDiskTypeUninitalized`, rejecting
  `SKUnmountOperation` with `com.apple.StorageKit` code 119 without invoking
  `diskarbitrationd` or `umount(8)`.
- Direct `umount(8)` and `FileManager.default.unmountVolume(at:options:)` both
  succeeded immediately before and after browsing `DCIM/Camera`, and `fskitd`
  terminated the volume's `MacMTPFSKit` process cleanly.

### Disk metadata persistence comparison

Alternating fresh mounts on the Pixel 6a (one warmup mount first to separate
first-access-after-attach and populate the real 6a snapshot), plus two mounts
with a copy of the Pixel 9a's 19,157-item (2.37 MB) snapshot:

| Condition | Decoded items | Snapshot decode | `loadResource` → `activateVolume` | Root | Storage (18) | `DCIM` (1) | `DCIM/Camera` cold (222) | `DCIM/Camera` warm | First 4 KB read |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Warmup (first access) | 826 | 4 ms | 88.0 ms | 1.2 ms | 55.6 ms | 26.7 ms | 627.2 ms | 5.8 ms | 122.7 ms |
| With 6a snapshot (n=3, median) | 830 | 3 ms | 67.0 ms | 1.5 ms | 41.4 ms | 9.8 ms | 263.9 ms | 6.1 ms | 114.9 ms |
| No snapshot (n=3, median) | 0 | 0 ms | 57.0 ms | 1.5 ms | 47.3 ms | 9.8 ms | 265.5 ms | 6.5 ms | 121.2 ms |
| With 19k snapshot (n=2, median) | 19,157 | 73 ms | 330.0 ms | 0.9 ms | 42.8 ms | 9.7 ms | 195.8 ms | 2.8 ms | 90.0 ms |

Under FSKit, `lookupItem` and `enumerateDirectory` always resolve through
`MTPFolderCache` (in-memory) or USB rather than reading the disk snapshot, so
the snapshot avoided zero USB transactions while adding ~273 ms to cold mount
startup on a 19k-item phone plus background JSON rewrites. Disk persistence has
been removed from `MTPMetadataCache`, keeping only the bounded in-memory cache.

### macOS 27 direct mount migration & volume icon — 2026-12-27

Adopted macOS 27.0+ (`FSClient.shared.mountSingleVolume`) and retired
`MacMTPMountHelper`, the LaunchDaemon, and the 1 MB carrier image:

- `FSGenericURLResource` mounted cleanly under `/Volumes/Pixel 6a`, but macOS
  mounted it without `MNT_LOCAL` (`DAVolumeNetwork = 1`), so Finder hid it from
  **Locations** unless Connected Servers was enabled, and App Sandbox denied
  `authorization-right-obtain system.volume.network.unmount`.
- Switching to a per-device local `FSPathURLResource` marker file
  (`~/Library/Caches/<bundleID>/devices/<stableID>.macmtp`) caused macOS to
  mount with `local = true` (`MNT_LOCAL`, `DAVolumeNetwork = 0`), listing
  **Pixel 6a** automatically under Finder's **Locations** and on the Desktop,
  with only one `MacMTPFSKit` process and working `diskutil unmount`, Finder
  Eject, and app Eject (with Hardened Runtime on the host app and App Sandbox
  retained on `MacMTPFSKit`).
- Added a standalone phone `MacMTPFSKit/VolumeIcon.icns` rendered from
  `Scripts/render-app-icon.swift` and exposed it at the volume root via a
  virtual hidden `.VolumeIcon.icns` file plus limited `FSVolume.XattrOperations`
  serving `com.apple.FinderInfo` (`kHasCustomIcon = 0x0400`) on the root
  directory only (`setXattr` returns `EROFS`).
