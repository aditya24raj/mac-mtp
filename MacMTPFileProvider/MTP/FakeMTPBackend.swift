import CoreGraphics
import Foundation
import ImageIO

/// An immutable, deterministic MTP-shaped device used by the File Provider proof of concept.
struct FakeMTPBackend: MTPBackend, Sendable {
    private enum FixtureContents: Sendable {
        case data(Data)
        case generationFailed
    }

    enum FixtureIDs {
        static let internalStorage = MTPItemID(storageID: 0x0001_0001)
        static let dcim = internalStorage.appending("DCIM")
        static let camera = dcim.appending("Camera")
        static let download = internalStorage.appending("Download")
        static let image1 = camera.appending("IMG_0001.jpg")
        static let image2 = camera.appending("IMG_0002.jpg")
        static let hello = download.appending("hello.txt")
    }

    static let helloText = helloText(for: .pixel)

    /// Number of synthetic files in a `Large` fixture folder.
    ///
    /// Zero keeps the fixtures small for tests. Raise it to measure what File
    /// Provider costs per item with no device involved: rebuild, relaunch the
    /// app with `--reset-fixtures` for a cold replica, then time listing the
    /// folder.
    static let largeFolderItemCount = 0

    private static let storageID: UInt32 = 0x0001_0001

    private let itemsByID: [MTPItemID: MTPItem]
    private let rootItemIDs: [MTPItemID]
    private let childItemIDsByParent: [MTPItemID: [MTPItemID]]
    private let contentsByID: [MTPItemID: FixtureContents]

    init(device: FakeDeviceDescriptor = .pixel) {
        let firstJPEG = Self.makeJPEG(seed: device.fixtureSeed + 1)
        let secondJPEG = Self.makeJPEG(seed: device.fixtureSeed + 2)
        let helloData = Data(Self.helloText(for: device).utf8)

        let items = [
            MTPItem(
                id: FixtureIDs.internalStorage,
                storageID: Self.storageID,
                parentID: nil,
                name: "Internal Storage",
                kind: .storage,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.dcim,
                storageID: Self.storageID,
                parentID: FixtureIDs.internalStorage,
                name: "DCIM",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.camera,
                storageID: Self.storageID,
                parentID: FixtureIDs.dcim,
                name: "Camera",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.download,
                storageID: Self.storageID,
                parentID: FixtureIDs.internalStorage,
                name: "Download",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.image1,
                storageID: Self.storageID,
                parentID: FixtureIDs.camera,
                name: "IMG_0001.jpg",
                kind: .file,
                size: firstJPEG.map { UInt64($0.count) }
            ),
            MTPItem(
                id: FixtureIDs.image2,
                storageID: Self.storageID,
                parentID: FixtureIDs.camera,
                name: "IMG_0002.jpg",
                kind: .file,
                size: secondJPEG.map { UInt64($0.count) }
            ),
            MTPItem(
                id: FixtureIDs.hello,
                storageID: Self.storageID,
                parentID: FixtureIDs.download,
                name: "hello.txt",
                kind: .file,
                size: UInt64(helloData.count)
            ),
        ]

        let largeFolderID = FixtureIDs.internalStorage.appending("Large")
        var allItems = items
        var largeChildIDs: [MTPItemID] = []
        if Self.largeFolderItemCount > 0 {
            allItems.append(
                MTPItem(
                    id: largeFolderID,
                    storageID: Self.storageID,
                    parentID: FixtureIDs.internalStorage,
                    name: "Large",
                    kind: .folder,
                    size: nil
                )
            )
            for index in 0..<Self.largeFolderItemCount {
                let name = String(format: "synthetic-%05d.jpg", index)
                let id = largeFolderID.appending(name)
                largeChildIDs.append(id)
                allItems.append(
                    MTPItem(
                        id: id,
                        storageID: Self.storageID,
                        parentID: largeFolderID,
                        name: name,
                        kind: .file,
                        size: UInt64(1_000 + index),
                        modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
                    )
                )
            }
        }

        itemsByID = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0) })
        rootItemIDs = [FixtureIDs.internalStorage]
        var children: [MTPItemID: [MTPItemID]] = [
            FixtureIDs.internalStorage: [FixtureIDs.dcim, FixtureIDs.download],
            FixtureIDs.dcim: [FixtureIDs.camera],
            FixtureIDs.camera: [FixtureIDs.image1, FixtureIDs.image2],
            FixtureIDs.download: [FixtureIDs.hello],
        ]
        if !largeChildIDs.isEmpty {
            children[FixtureIDs.internalStorage]?.append(largeFolderID)
            children[largeFolderID] = largeChildIDs
        }
        childItemIDsByParent = children
        contentsByID = [
            FixtureIDs.image1: firstJPEG.map(FixtureContents.data) ?? .generationFailed,
            FixtureIDs.image2: secondJPEG.map(FixtureContents.data) ?? .generationFailed,
            FixtureIDs.hello: .data(helloData),
        ]
    }

    static func helloText(for device: FakeDeviceDescriptor) -> String {
        "Hello from \(device.displayName) via mac-mtp.\n"
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? {
        itemsByID[id]
    }

    func rootItems() async throws -> [MTPItem] {
        rootItemIDs.compactMap { itemsByID[$0] }
    }

    func workingSetItems() async throws -> [MTPItem] {
        // Deliberately just the storage roots, matching LibMTPBackend. Walking
        // the whole tree here made the fixtures useless for measuring folder
        // browsing: fileproviderd ingested every item at connect, so a large
        // folder was already in the replica before Finder ever opened it and
        // appeared fast for a reason no real device shares.
        rootItemIDs.compactMap { itemsByID[$0] }
    }

    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        let container = try itemValue(for: itemID)
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(itemID)
        }

        return (childItemIDsByParent[itemID] ?? []).compactMap { itemsByID[$0] }
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        try itemValue(for: id)
    }

    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws {
        let requestedItem = try itemValue(for: id)
        guard requestedItem.kind == .file, let contents = contentsByID[id] else {
            throw MTPBackendError.contentsUnavailable(id)
        }

        guard case .data(let data) = contents else {
            throw MTPBackendError.contentGenerationFailed(id)
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
        progress?.report(sent: UInt64(data.count), total: UInt64(data.count))
    }

    func thumbnail(for id: MTPItemID) async throws -> Data? {
        let requestedItem = try itemValue(for: id)
        guard requestedItem.kind == .file,
              case .data(let data)? = contentsByID[id],
              data.starts(with: [0xff, 0xd8])
        else {
            // Matches a real device: only image objects carry a preview.
            return nil
        }
        return data
    }

    private func itemValue(for id: MTPItemID) throws -> MTPItem {
        guard let item = itemsByID[id] else {
            throw MTPBackendError.itemNotFound(id)
        }
        return item
    }

    private static func makeJPEG(seed: Int) -> Data? {
        let width = 96
        let height = 64
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let baseHue = CGFloat(seed) * 0.17
        context.setFillColor(
            red: 0.12 + baseHue,
            green: 0.30,
            blue: 0.72 - baseHue / 2,
            alpha: 1
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.setFillColor(red: 0.95, green: 0.75 - baseHue, blue: 0.20 + baseHue, alpha: 1)
        context.fill(CGRect(x: 12 + seed * 5, y: 10, width: 52, height: 28))

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.86)
        context.fillEllipse(in: CGRect(x: 54 - seed * 3, y: 34, width: 24, height: 24))

        guard let image = context.makeImage(),
              let output = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                  output,
                  "public.jpeg" as CFString,
                  1,
                  nil
              )
        else {
            return nil
        }

        let properties = [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }

        return output as Data
    }
}
