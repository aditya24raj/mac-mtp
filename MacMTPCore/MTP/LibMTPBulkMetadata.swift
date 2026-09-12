import CLibMTP
import Dispatch
import Foundation

// Reading a folder's metadata in three folder-scoped transactions instead of
// one per child, and the decision about whether this device can be asked at
// all. Split out of LibMTPBackend because it is the one path with a fallback
// behind it: everything here can decline, and `performListing` reads a nil as
// "use per-object metadata".

extension LibMTPBackend {
    func bulkListing(
        folderID: MTPItemID,
        folderHandle: UInt32,
        handles: [UInt32],
        lane: MTPUSBScheduler.Lane
    ) async throws -> FolderRead? {
        guard bulkMetadata.isEnabled, handles.count >= MTPTuning.bulkFolderThreshold else {
            return nil
        }

        let bulkStart = DispatchTime.now()
        // MTP reports objects directly inside a storage with parent object 0,
        // so a storage root is queryable the same way.
        let queryHandle = folderID.kind == .storage ? 0 : folderHandle
        guard let bulk = try await session.perform(lane: lane, { device in
            Self.bulkChildren(
                from: device,
                folderID: folderID,
                parentHandle: queryHandle,
                handles: handles
            )
        }) else {
            // A rejection costs the shim's own two attempts before it reports
            // one, and every folder above the threshold now asks. On a
            // responder that simply cannot answer this query that is pure
            // waste repeated per folder, so stop asking once it is clear —
            // while leaving room for a phone that failed one folder because it
            // was busy.
            if bulkMetadata.recordRejection() {
                Self.logger.notice(
                    "Device does not answer bulk folder metadata; using per-item metadata for this session"
                )
            } else {
                Self.logger.notice("Device rejected bulk folder metadata; using per-item fallback")
            }
            return nil
        }
        bulkMetadata.recordAnswer()

        let liveHandles = Set(handles)
        let live = bulk.entries.filter { liveHandles.contains($0.handle) }
        // Objects the phone removed between the two reads are normal, and on a
        // large folder tolerating a few of them is much cheaper than re-reading
        // thousands of objects one at a time. On a small folder it is not: three
        // missing out of eight is most of the folder silently gone, and the
        // fallback it would avoid costs eight round trips. So the slack only
        // applies where falling back is what actually hurts.
        let maximumMissing = handles.count >= MTPTuning.bulkMissingToleranceFloor
            ? max(3, handles.count / 100)
            : 0
        guard handles.count - live.count <= maximumMissing else {
            Self.logger.notice(
                "Rejected incomplete bulk folder metadata: \(live.count) of \(handles.count) handles"
            )
            return nil
        }

        // What verification tests is whether this build reads this libmtp's
        // structure layout correctly, which is a fact about the process and not
        // about the folder. Once a real comparison has agreed, no later folder
        // can fail for the reason this check exists, so it stops costing three
        // metadata round trips on every folder read.
        if bulkMetadata.needsVerification {
            switch try await session.perform(lane: lane, { device in
                Self.bulkResultsMatchPerObjectMetadata(live, device: device)
            }) {
            case .matched:
                bulkMetadata.recordVerified()
            case .inconclusive:
                // Every sampled object had vanished by the time it was read
                // back. That is normal on a live phone and proves nothing, so
                // the next folder is sampled too.
                break
            case .mismatched:
                // Wrong-but-plausible values mean this build is misreading
                // libmtp's layout. Per-object metadata is the only trustworthy
                // source for the rest of the session.
                bulkMetadata.disable()
                Self.logger.error(
                    "Bulk folder metadata disagreed with per-object metadata; disabling it for this session"
                )
                return nil
            }
        }

        // The transaction count is the measurement this path is tuned on: one
        // means the responder described the whole folder at once, and five means
        // it refused and the older property-at-a-time shape carried it.
        Self.logger.info(
            """
            Loaded \(live.count) items with bulk folder metadata in \
            \(DispatchTime.millisecondsSince(bulkStart)) ms \
            over \(bulk.transactions) USB transaction(s)
            """
        )
        var read = FolderRead()
        for entry in live {
            read.items.append(entry.item)
            read.handlesByName[entry.item.name] = entry.handle
        }
        // Accepting a result a few objects short is a separate judgement from
        // calling it a complete account of the folder: the tolerance above says
        // this listing is worth keeping, not that everything absent from it is
        // gone from the phone. The handles it could not place are handed back
        // so they can be asked about one at a time, which is how a folder that
        // was merely busy ends up whole.
        let described = Set(live.map(\.handle))
        read.undescribedHandles = handles.filter { !described.contains($0) }
        return read
    }

    private struct BulkEntry {
        let item: MTPItem
        let handle: UInt32
    }

    enum BulkVerification {
        /// At least one entry was read back and agreed.
        case matched
        /// An entry was read back and disagreed.
        case mismatched
        /// Nothing could be compared, because every sampled object had gone.
        case inconclusive
    }

    /// Reads a few entries back through the per-object path this shim replaces.
    /// A libmtp whose structure layout differs from the one the shim mirrors
    /// returns plausible-looking values rather than an error, so the only real
    /// defense is comparing against metadata read the slow, supported way.
    ///
    /// The inconclusive case is what keeps this honest as a once-per-device
    /// check: a run where every sample had vanished compared nothing, and
    /// treating that as agreement would retire the check without it ever having
    /// looked at anything.
    private static func bulkResultsMatchPerObjectMetadata(
        _ entries: [BulkEntry],
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> BulkVerification {
        let sampleIndices = Set([0, entries.count / 2, entries.count - 1])
        var compared = 0
        for index in sampleIndices.sorted() {
            guard entries.indices.contains(index) else { continue }
            let entry = entries[index]
            guard let file = LIBMTP_Get_Filemetadata(device, entry.handle) else {
                // The object disappeared between the two reads. That is normal
                // on a live phone and says nothing about the layout.
                LIBMTP_Clear_Errorstack(device)
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }

            let name = file.pointee.filename.map { String(cString: $0) }
            let isFolder = file.pointee.filetype == LIBMTP_FILETYPE_FOLDER
            guard name == entry.item.name,
                  isFolder == (entry.item.kind == .folder),
                  isFolder || file.pointee.filesize == entry.item.size
            else {
                return .mismatched
            }
            compared += 1
        }
        return compared > 0 ? .matched : .inconclusive
    }

    private static func bulkChildren(
        from device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        folderID: MTPItemID,
        parentHandle: UInt32,
        handles: [UInt32]
    ) -> (entries: [BulkEntry], transactions: Int)? {
        var metadata: UnsafeMutablePointer<macmtp_child_metadata_t>?
        var count = 0
        var transactions: Int32 = 0
        // The child list is handed over rather than asked for. A depth-one
        // property list describes the folder itself and, on some responders,
        // objects belonging to other parents; the shim used to spend a whole
        // ParentObject transaction sorting that out when this list already
        // says it. Measured on a Pixel 6a's 1924-item camera folder, that one
        // query was 63 to 108 ms.
        guard handles.withUnsafeBufferPointer({ buffer in
            macmtp_get_folder_children_metadata(
                device,
                parentHandle,
                buffer.baseAddress,
                buffer.count,
                &metadata,
                &count,
                &transactions
            )
        }) == 0 else {
            return nil
        }
        defer { macmtp_free_folder_children_metadata(metadata, count) }
        guard let metadata, count > 0 else { return ([], Int(transactions)) }

        let entries: [BulkEntry] = (0..<count).compactMap { index in
            let value = metadata[index]
            guard let filename = value.filename else { return nil }
            let name = String(cString: filename)
            guard !name.isEmpty else { return nil }
            let isFolder = value.object_format == MACMTP_FORMAT_ASSOCIATION
            return BulkEntry(
                item: MTPItem(
                    id: folderID.appending(name),
                    kind: isFolder ? .folder : .file,
                    size: isFolder ? nil : value.object_size
                    // No modification date. Asking for one is a fourth
                    // folder-scoped transaction, and DateModified measured 525
                    // to 581 ms against the whole read's 1229 ms on a Pixel
                    // 6a's camera folder — a 43% slower folder for a column.
                    // Finder can still show the item when this optional
                    // device property is unavailable.
                ),
                handle: value.object_id
            )
        }
        return (entries, Int(transactions))
    }
}

/// Whether the version-pinned bulk-property shim may still be used for this
/// device, and whether it has yet been checked against per-object metadata. It
/// is switched off for the rest of the session as soon as its results fail
/// verification.
final class MTPBulkMetadataSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var verified = false
    private var consecutiveRejections = 0

    var isEnabled: Bool { lock.withLock { enabled } }

    /// Whether the next bulk result should be sampled back through the
    /// per-object path. True until one comparison has actually agreed.
    var needsVerification: Bool { lock.withLock { !verified } }

    func recordVerified() { lock.withLock { verified = true } }

    /// Records a folder the shim could not answer for. Returns `true` the one
    /// time that retires the bulk path.
    func recordRejection() -> Bool {
        lock.withLock {
            consecutiveRejections += 1
            guard enabled, consecutiveRejections >= MTPTuning.bulkRejectionsBeforeDisabling else {
                return false
            }
            enabled = false
            return true
        }
    }

    /// Records a folder the shim did answer for, whatever the result turns out
    /// to say. One answer proves the query shape works, so a later isolated
    /// failure starts counting again from zero.
    func recordAnswer() { lock.withLock { consecutiveRejections = 0 } }

    func disable() { lock.withLock { enabled = false } }
}
