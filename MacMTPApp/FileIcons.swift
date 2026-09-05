import AppKit
import UniformTypeIdentifiers

/// The icons the grid draws for device items.
///
/// A phone's folders and files are not on this Mac, so `NSWorkspace`'s
/// path-based icon lookup can't be used. What *can* be used is its type-based
/// lookup: the extension gives a `UTType`, and macOS hands back the same icon
/// Finder would draw for a local file of that type. That is why a JPEG with no
/// thumbnail yet still looks like a JPEG rather than a generic page.
///
/// Icons are rendered once per type and kept: a folder of ten thousand photos
/// asks for the same icon ten thousand times as it scrolls.
@MainActor
enum FileIcons {
    private static var cache: [String: NSImage] = [:]

    static func storageIcon() -> NSImage {
        icon(forCacheKey: "\u{1}storage") {
            NSWorkspace.shared.icon(for: .volume)
        }
    }

    static func folderIcon() -> NSImage {
        icon(forCacheKey: "\u{1}folder") {
            NSWorkspace.shared.icon(for: .folder)
        }
    }

    /// The icon macOS uses for a file of this name's type — falling back to
    /// the plain document icon for an extension the system doesn't know, and
    /// for a name with no extension at all.
    static func fileIcon(forName name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        return icon(forCacheKey: ext.isEmpty ? "\u{1}data" : ext) {
            let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            return NSWorkspace.shared.icon(for: type ?? .data)
        }
    }

    private static func icon(forCacheKey key: String, make: () -> NSImage) -> NSImage {
        if let cached = cache[key] { return cached }
        // `NSWorkspace` hands back a shared instance; resizing it in place
        // would resize every other caller's copy of that icon too.
        let image = (make().copy() as? NSImage) ?? make()
        image.size = NSSize(width: 64, height: 64)
        cache[key] = image
        return image
    }
}
