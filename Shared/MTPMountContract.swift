import Foundation

/// The shared boundary between the host app and the FSKit module.
enum MTPMountContract {
    static let fileSystemShortName = "macmtp"
    static let pathResourceExtension = "macmtp"
    static let stableIDPattern = #"^mtp-[0-9a-f]{16,64}$"#

    static var appBundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "io.github.aditya24raj.mac-mtp"
    }

    static var extensionBundleIdentifier: String { appBundleIdentifier + ".fskit" }

    static func validate(stableID: String) -> Bool {
        stableID.range(of: stableIDPattern, options: .regularExpression) != nil
    }

    /// The per-device marker file passed to `FSPathURLResource`. Using a local
    /// file resource lets macOS mount the volume as `local` (`DAVolumeNetwork = 0`),
    /// so Finder lists the phone under Locations automatically.
    static func pathResourceURL(for stableID: String, in directory: URL) throws -> URL {
        guard validate(stableID: stableID) else { throw MTPMountContractError.invalidStableID }
        return directory.appendingPathComponent(
            "\(stableID).\(pathResourceExtension)",
            isDirectory: false
        )
    }

    static func stableID(fromPathURL url: URL) -> String? {
        guard url.isFileURL,
              url.pathExtension.lowercased() == pathResourceExtension
        else { return nil }
        let candidate = url.deletingPathExtension().lastPathComponent
        return validate(stableID: candidate) ? candidate : nil
    }
}

enum MTPMountContractError: LocalizedError {
    case invalidStableID

    var errorDescription: String? {
        switch self {
        case .invalidStableID: "The device identifier is invalid."
        }
    }
}
