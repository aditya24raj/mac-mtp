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

## Deferred

Disk metadata persistence is unchanged. Before removing it, compare cold startup
and root/nested-folder browsing with and without snapshots on the same device,
separating the first access after attachment from subsequent reads. Historical
numbers in Measurements are provenance, not a fresh cache-removal comparison.
