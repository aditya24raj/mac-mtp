import FSKit
import Foundation

final class MTPFSItem: FSItem, @unchecked Sendable {
    enum Payload: Sendable {
        case root
        case volumeIcon
        case item(MTPItem)
    }

    let identifier: FSItem.Identifier
    private let lock = NSLock()
    private var storedPayload: Payload

    init(identifier: FSItem.Identifier, payload: Payload) {
        self.identifier = identifier
        storedPayload = payload
        super.init()
    }

    var model: MTPItem? {
        guard case .item(let item) = lock.withLock({ storedPayload }) else { return nil }
        return item
    }

    var isVolumeIcon: Bool {
        if case .volumeIcon = lock.withLock({ storedPayload }) { return true }
        return false
    }

    var isDirectory: Bool {
        switch lock.withLock({ storedPayload }) {
        case .root:
            true
        case .volumeIcon:
            false
        case .item(let item):
            item.kind.isContainer
        }
    }

    func update(with model: MTPItem) {
        lock.withLock { storedPayload = .item(model) }
    }
}

final class MTPFSItemTable: @unchecked Sendable {
    private let lock = NSLock()
    /// 2 is `.rootDirectory`, 3 is reserved for the virtual `.VolumeIcon.icns`.
    private var nextIdentifier: UInt64 = 4
    private var identifiersByMTPID: [MTPItemID: FSItem.Identifier] = [:]
    private var itemsByMTPID: [MTPItemID: MTPFSItem] = [:]

    let root = MTPFSItem(identifier: .rootDirectory, payload: .root)
    let volumeIcon = MTPFSItem(identifier: FSItem.Identifier(rawValue: 3)!, payload: .volumeIcon)

    func item(for model: MTPItem) -> MTPFSItem {
        lock.withLock {
            if let existing = itemsByMTPID[model.id] {
                existing.update(with: model)
                return existing
            }
            let identifier = identifierLocked(for: model.id)
            let item = MTPFSItem(identifier: identifier, payload: .item(model))
            itemsByMTPID[model.id] = item
            return item
        }
    }

    func identifier(for model: MTPItem) -> FSItem.Identifier {
        lock.withLock { identifierLocked(for: model.id) }
    }

    func parentIdentifier(for model: MTPItem) -> FSItem.Identifier {
        guard let parent = model.parentID else { return .rootDirectory }
        return lock.withLock { identifierLocked(for: parent) }
    }

    func remove(_ item: MTPFSItem) {
        guard let model = item.model else { return }
        _ = lock.withLock { itemsByMTPID.removeValue(forKey: model.id) }
    }

    func removeAll() {
        lock.withLock {
            identifiersByMTPID.removeAll()
            itemsByMTPID.removeAll()
            nextIdentifier = 4
        }
    }

    private func identifierLocked(for id: MTPItemID) -> FSItem.Identifier {
        if let existing = identifiersByMTPID[id] { return existing }
        let value = FSItem.Identifier(rawValue: nextIdentifier)!
        nextIdentifier += 1
        identifiersByMTPID[id] = value
        return value
    }
}
