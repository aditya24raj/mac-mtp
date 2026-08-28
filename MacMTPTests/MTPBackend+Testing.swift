import Foundation

extension MTPBackend {
    func deleteItem(_ id: MTPItemID) async throws {
        try await deleteItem(id, recursive: true)
    }

    func fetchContents(of id: MTPItemID, to destination: URL) async throws {
        try await fetchContents(of: id, to: destination, progress: nil)
    }

    /// Every child of a container, however many pages that takes.
    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        var items: [MTPItem] = []
        var offset = 0
        while true {
            let page = try await childrenPage(of: itemID, offset: offset, limit: 1_000)
            items += page.items
            guard let nextOffset = page.nextOffset else { return items }
            offset = nextOffset
        }
    }
}
