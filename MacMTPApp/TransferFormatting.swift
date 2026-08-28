import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Measuring and formatting for the transfers panel: breaking a name into
// lines, byte counts and rates, and a progress bar drawn from shapes.
// Each of these exists because the stock way of doing it misbehaves inside
// that panel specifically; the comments say how.

/// Breaks a file name into lines that fit a given width.
///
/// This exists because SwiftUI's own wrapping cannot be used in the transfers
/// panel: a `Text` there that may occupy more than one line aborts
/// AttributeGraph while the panel lays out. Measuring with the same font and
/// rendering each line as its own single-line `Text` produces the same result
/// without going near that path.
enum TransferNameLines {
    @MainActor
    static func lines(
        _ name: String,
        width: CGFloat,
        fontSize: CGFloat,
        maximum: Int
    ) -> [String] {
        let font = NSFont.systemFont(ofSize: fontSize)
        func fits(_ text: Substring) -> Bool {
            (String(text) as NSString).size(withAttributes: [.font: font]).width <= width
        }

        var lines: [String] = []
        var rest = Substring(name)
        while !rest.isEmpty, lines.count < maximum {
            if fits(rest) {
                lines.append(String(rest))
                rest = ""
                break
            }
            // The last line keeps the remainder and is truncated when drawn,
            // so the tail of a very long name is never silently dropped.
            guard lines.count < maximum - 1 else { break }

            // Largest prefix that still fits, by bisection.
            var low = rest.startIndex
            var high = rest.endIndex
            while rest.distance(from: low, to: high) > 1 {
                let middle = rest.index(low, offsetBy: rest.distance(from: low, to: high) / 2)
                if fits(rest[rest.startIndex..<middle]) {
                    low = middle
                } else {
                    high = middle
                }
            }
            guard low > rest.startIndex else { break }
            lines.append(String(rest[rest.startIndex..<low]))
            rest = rest[low...]
        }

        if !rest.isEmpty {
            lines.append(String(rest))
        }
        return lines.isEmpty ? [name] : lines
    }
}

enum TransferFormat {
    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        bytes(UInt64(max(0, bytesPerSecond))) + "/s"
    }

    /// `nil` past an hour, where an estimate from a phone's USB throughput is
    /// not worth showing as if it were one.
    static func duration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < 3600 else { return nil }
        if seconds < 60 {
            return "\(max(1, Int(seconds.rounded())))s"
        }
        let minutes = Int(seconds) / 60
        let remainder = Int(seconds) % 60
        return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
    }

    @MainActor
    static func icon(forFileNamed name: String) -> NSImage {
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}

/// Drawn from shapes rather than a `ProgressView`.
///
/// The stock control is `NSProgressIndicator` behind a representable, and in the
/// live panel it intermittently painted nothing at all: with a copy running, the
/// row showed its name and its byte counts with an empty gap where the bar
/// belonged, then drew normally on the next file. That could not be reproduced
/// offscreen, which is the point — two capsules cannot fail to draw, they have
/// no view lifecycle to get wrong, and the geometry stops depending on how
/// AppKit feels about a window that is resizing and not key.
struct TransferProgressBar: View {
    /// `nil` before the size is known, which draws the empty track that goes
    /// with the row's "Starting…".
    let fraction: Double?

    /// Finder's copy window bar, near enough.
    private let height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.15))
                if let fraction {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * min(1, max(0, fraction)))
                }
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityValue(
            fraction.map { "\(Int($0 * 100)) percent" } ?? "Starting"
        )
    }
}
