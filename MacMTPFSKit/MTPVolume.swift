import Darwin
@preconcurrency import FSKit
import Foundation

protocol MTPDevicePresenceMonitoring: AnyObject, Sendable {
    func start()
    func stop()
}

final class MTPVolume: FSVolume, FSVolume.Operations,
    FSVolume.OpenCloseOperations, FSVolume.ReadWriteOperations, @unchecked Sendable
{
    private let descriptor: MTPDeviceDescriptor
    private let backend: any MTPReadOnlyBackend
    private let itemTable = MTPFSItemTable()
    private let operationLock = NSLock()
    private var operations: [UUID: Task<Void, Never>] = [:]
    private var isInvalidated = false
    private var presenceMonitor: (any MTPDevicePresenceMonitoring)?

    init(
        descriptor: MTPDeviceDescriptor,
        backend: any MTPReadOnlyBackend,
        presenceMonitorFactory: ((
            MTPDeviceDescriptor,
            @escaping @Sendable () -> Void
        ) -> any MTPDevicePresenceMonitoring)? = nil,
        onDisconnect: @escaping @Sendable () -> Void = {}
    ) {
        self.descriptor = descriptor
        self.backend = backend
        super.init(
            volumeID: FSVolume.Identifier(uuid: MTPVolumeIdentity.make(for: descriptor.stableID)),
            volumeName: FSFileName(string: descriptor.displayName)
        )
        if let presenceMonitorFactory {
            let monitor = presenceMonitorFactory(descriptor) { [weak self] in
                self?.invalidate(deviceDisconnected: true)
                onDisconnect()
            }
            presenceMonitor = monitor
            monitor.start()
        }
    }

    func invalidate() {
        invalidate(deviceDisconnected: false)
    }

    func invalidate(deviceDisconnected: Bool) {
        let tasks: [Task<Void, Never>] = operationLock.withLock {
            guard !isInvalidated else { return [] }
            isInvalidated = true
            let tasks = Array(operations.values)
            operations.removeAll()
            return tasks
        }
        presenceMonitor?.stop()
        presenceMonitor = nil
        tasks.forEach { $0.cancel() }
        backend.invalidate(deviceDisconnected: deviceDisconnected)
        itemTable.removeAll()
    }

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    var maximumXattrSizeInBits: Int { 0 }
    var maximumFileSizeInBits: Int { 64 }

    var requestedMountOptions: FSVolume.MountOptions = .readOnly

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let result = FSVolume.SupportedCapabilities()
        result.supportsPersistentObjectIDs = false
        result.supportsSymbolicLinks = false
        result.supportsHardLinks = false
        result.supportsJournal = false
        result.supportsActiveJournal = false
        result.supportsSparseFiles = false
        result.supportsZeroRuns = false
        result.supportsFastStatFS = true
        result.supports2TBFiles = true
        result.supportsOpenDenyModes = false
        result.supportsHiddenFiles = true
        result.supports64BitObjectIDs = true
        result.doesNotSupportImmutableFiles = true
        result.doesNotSupportSettingFilePermissions = true
        result.caseFormat = .sensitive
        return result
    }

    var volumeStatistics: FSStatFSResult {
        let result = FSStatFSResult(fileSystemTypeName: "macmtp")
        result.blockSize = 4096
        result.ioSize = 1024 * 1024
        result.totalBytes = descriptor.storages.reduce(0) { $0 + $1.capacityBytes }
        result.freeBytes = descriptor.storages.reduce(0) { $0 + $1.freeBytes }
        result.availableBytes = result.freeBytes
        result.usedBytes = result.totalBytes - result.freeBytes
        return result
    }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        reply(nil)
    }

    func unmount(replyHandler reply: @escaping () -> Void) {
        invalidate()
        reply()
    }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping ((any Error)?) -> Void) {
        reply(nil)
    }

    func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem,
        replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        guard isActive else {
            reply(nil, MTPFSError.posix(.ENXIO))
            return
        }
        guard let item = item as? MTPFSItem else {
            reply(nil, MTPFSError.posix(.EINVAL))
            return
        }
        reply(attributes(for: item), nil)
    }

    func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        reply(nil, MTPFSError.posix(.EROFS))
    }

    func lookupItem(
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard isActive else {
            reply(nil, nil, MTPFSError.posix(.ENXIO))
            return
        }
        guard let directory = directory as? MTPFSItem, directory.isDirectory else {
            reply(nil, nil, MTPFSError.posix(.ENOTDIR))
            return
        }
        submit { [self] in
            do {
                let children = try await self.children(of: directory)
                try Task.checkCancellation()
                guard let model = children.first(where: {
                    $0.name == name.string
                }) else {
                    reply(nil, nil, MTPFSError.posix(.ENOENT))
                    return
                }
                reply(self.itemTable.item(for: model), FSFileName(string: model.name), nil)
            } catch {
                reply(nil, nil, MTPFSError.bridge(error))
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        if let item = item as? MTPFSItem { itemTable.remove(item) }
        reply(nil)
    }

    func readSymbolicLink(
        _ item: FSItem,
        replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, MTPFSError.posix(.ENOTSUP))
    }

    func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes: FSItem.SetAttributesRequest,
        replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, nil, MTPFSError.posix(.EROFS))
    }

    func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, nil, MTPFSError.posix(.EROFS))
    }

    func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, MTPFSError.posix(.EROFS))
    }

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler reply: @escaping ((any Error)?) -> Void
    ) {
        reply(MTPFSError.posix(.EROFS))
    }

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, MTPFSError.posix(.EROFS))
    }

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes requestedAttributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler reply: @escaping @Sendable (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        guard isActive else {
            reply(.initial, MTPFSError.posix(.ENXIO))
            return
        }
        guard let directory = directory as? MTPFSItem, directory.isDirectory else {
            reply(.initial, MTPFSError.posix(.ENOTDIR))
            return
        }
        let includesDots = requestedAttributes == nil
        submit { [self] in
            do {
                let children = try await self.children(of: directory)
                try Task.checkCancellation()
                let currentVerifier = Self.verifier(for: children)
                guard verifier == .initial || verifier == currentVerifier else {
                    reply(currentVerifier, MTPFSError.posix(.ESTALE))
                    return
                }
                let prefixCount = includesDots ? 2 : 0
                let indexFromCookie = Int(cookie.rawValue)
                guard let startingIndex = Self.directoryIndex(
                    cookie: indexFromCookie,
                    prefixCount: prefixCount,
                    childCount: children.count
                ) else {
                    reply(.initial, MTPFSError.posix(.EINVAL))
                    return
                }
                var index = startingIndex

                while index < prefixCount + children.count {
                    try Task.checkCancellation()
                    let packed: Bool
                    if includesDots && index < 2 {
                        let isDot = index == 0
                        packed = packer.packEntry(
                            name: FSFileName(string: isDot ? "." : ".."),
                            itemType: .directory,
                            itemID: isDot ? directory.identifier : self.parentIdentifier(for: directory),
                            nextCookie: FSDirectoryCookie(rawValue: UInt64(index + 1)),
                            attributes: nil
                        )
                    } else {
                        let model = children[index - prefixCount]
                        let node = self.itemTable.item(for: model)
                        packed = packer.packEntry(
                            name: FSFileName(string: model.name),
                            itemType: model.kind.isContainer ? .directory : .file,
                            itemID: node.identifier,
                            nextCookie: FSDirectoryCookie(rawValue: UInt64(index + 1)),
                            attributes: includesDots ? nil : self.attributes(for: node)
                        )
                    }
                    guard packed else { break }
                    index += 1
                }
                reply(currentVerifier, nil)
            } catch {
                reply(.initial, MTPFSError.bridge(error))
            }
        }
    }

    func activate(
        options: FSTaskOptions,
        replyHandler reply: @escaping (FSItem?, (any Error)?) -> Void
    ) {
        reply(isActive ? itemTable.root : nil, isActive ? nil : MTPFSError.posix(.ENXIO))
    }

    func deactivate(
        options: FSDeactivateOptions,
        replyHandler reply: @escaping ((any Error)?) -> Void
    ) {
        invalidate()
        reply(nil)
    }

    func openItem(
        _ item: FSItem,
        modes: FSVolume.OpenModes,
        replyHandler reply: @escaping ((any Error)?) -> Void
    ) {
        guard isActive else {
            reply(MTPFSError.posix(.ENXIO))
            return
        }
        guard item is MTPFSItem else {
            reply(MTPFSError.posix(.EINVAL))
            return
        }
        reply(modes.contains(.write) ? MTPFSError.posix(.EROFS) : nil)
    }

    func closeItem(
        _ item: FSItem,
        modes: FSVolume.OpenModes,
        replyHandler reply: @escaping ((any Error)?) -> Void
    ) {
        reply(nil)
    }

    func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer,
        replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void
    ) {
        guard isActive else {
            reply(0, MTPFSError.posix(.ENXIO))
            return
        }
        guard let item = item as? MTPFSItem, let model = item.model,
              model.kind == .file, offset >= 0, length >= 0, length <= buffer.length
        else {
            reply(0, MTPFSError.posix(.EINVAL))
            return
        }
        submit { [self] in
            do {
                let data = try await self.readData(
                    from: model,
                    offset: UInt64(offset),
                    length: length
                )
                _ = buffer.withUnsafeMutableBytes { destination in
                    data.copyBytes(to: destination.bindMemory(to: UInt8.self))
                }
                reply(data.count, nil)
            } catch {
                reply(0, MTPFSError.bridge(error))
            }
        }
    }

    func readData(from item: MTPItem, offset: UInt64, length: Int) async throws -> Data {
        guard isActive else { throw MTPFSError.posix(.ENXIO) }
        let data = try await backend.readContents(of: item.id, offset: offset, length: length)
        try Task.checkCancellation()
        return data
    }

    /// Runs a read through the same tracked-operation path used by FSKit.
    /// Kept internal so the test target can verify unplug cancellation without
    /// manufacturing an `FSMutableFileDataBuffer`, which FSKit constructs.
    func trackedReadData(from item: MTPItem, offset: UInt64, length: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            submit { [self] in
                do {
                    continuation.resume(
                        returning: try await readData(from: item, offset: offset, length: length)
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t,
        replyHandler reply: @escaping (Int, (any Error)?) -> Void
    ) {
        reply(0, MTPFSError.posix(.EROFS))
    }

    private func children(of directory: MTPFSItem) async throws -> [MTPItem] {
        guard let model = directory.model else { return try await backend.rootItems() }
        return try await backend.directorySnapshot(of: model.id)
    }

    private var isActive: Bool {
        operationLock.withLock { !isInvalidated }
    }

    private func submit(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        let task = Task { [weak self] in
            await operation()
            _ = self?.operationLock.withLock { self?.operations.removeValue(forKey: id) }
        }
        let shouldCancel = operationLock.withLock {
            guard !isInvalidated else { return true }
            operations[id] = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    /// A verifier follows the directory snapshot rather than the lifetime of
    /// the volume. If the phone changes the folder between packed batches,
    /// FSKit receives ESTALE and restarts instead of combining two generations.
    static func verifier(for items: [MTPItem]) -> FSDirectoryVerifier {
        var hash: UInt64 = 0xcbf29ce484222325
        for item in items {
            for byte in item.id.rawValue.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            }
            for byte in item.name.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            }
            hash = (hash ^ (item.size ?? UInt64.max)) &* 0x100000001b3
            for byte in item.kind.rawValue.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            }
            if let date = item.modificationDate {
                hash = (hash ^ date.timeIntervalSince1970.bitPattern) &* 0x100000001b3
            }
        }
        return FSDirectoryVerifier(rawValue: hash == 0 ? 1 : hash)
    }

    static func directoryIndex(
        cookie: Int,
        prefixCount: Int,
        childCount: Int
    ) -> Int? {
        guard cookie >= 0, cookie <= prefixCount + childCount else { return nil }
        return cookie
    }

    private func parentIdentifier(for item: MTPFSItem) -> FSItem.Identifier {
        guard let model = item.model else { return .rootDirectory }
        return itemTable.parentIdentifier(for: model)
    }

    private func attributes(for item: MTPFSItem) -> FSItem.Attributes {
        let result = FSItem.Attributes()
        let isDirectory = item.isDirectory
        result.type = isDirectory ? .directory : .file
        result.mode = UInt32(isDirectory ? S_IFDIR | 0o555 : S_IFREG | 0o444)
        result.linkCount = isDirectory ? 2 : 1
        result.flags = 0
        result.size = item.model?.size ?? 0
        result.allocSize = result.size
        result.fileID = item.identifier
        result.parentID = parentIdentifier(for: item)
        let timestamp = item.model?.modificationDate?.timeIntervalSince1970 ?? 0
        let time = timespec(tv_sec: Int(timestamp), tv_nsec: 0)
        result.modifyTime = time
        result.changeTime = time
        result.accessTime = time
        result.birthTime = time
        result.supportsLimitedXAttrs = false
        result.inhibitKernelOffloadedIO = true
        return result
    }
}
