import Foundation
import Security

/// The shared boundary between the GUI, privileged helper, and FSKit module.
enum MTPMountContract {
    static let carrierHeader = "MACMTP-CARRIER-V1\n"
    static let carrierSize: off_t = 1024 * 1024
    static let helperSuffix = ".mount-helper"
    static let stableIDPattern = #"^mtp-[0-9a-f]{16,64}$"#

    static var appBundleIdentifier: String {
        let identifier = currentSigningIdentity.identifier
        return identifier.hasSuffix(helperSuffix)
            ? String(identifier.dropLast(helperSuffix.count))
            : identifier
    }

    static var helperBundleIdentifier: String { appBundleIdentifier + helperSuffix }
    static var serviceName: String { helperBundleIdentifier }
    static var carrierDirectory: String { "/private/var/run/\(appBundleIdentifier)" }
    static var extensionBundleIdentifier: String { appBundleIdentifier + ".fskit" }

    static var helperRequirement: String {
        signingRequirement(identifier: helperBundleIdentifier)
    }

    static var clientRequirement: String {
        signingRequirement(identifier: appBundleIdentifier)
    }

    static func validate(stableID: String) -> Bool {
        stableID.range(of: stableIDPattern, options: .regularExpression) != nil
    }

    static func mountPoint(stableID: String, displayName: String) throws -> URL {
        guard validate(stableID: stableID) else { throw MTPMountContractError.invalidStableID }
        let safeName = displayName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeName.isEmpty, safeName.utf8.count <= 120 else {
            throw MTPMountContractError.invalidDisplayName
        }
        return URL(fileURLWithPath: "/Volumes/Mac MTP - \(safeName) (\(stableID.dropFirst(4)))", isDirectory: true)
    }

    static func carrierPayload(stableID: String) throws -> Data {
        guard validate(stableID: stableID) else { throw MTPMountContractError.invalidStableID }
        return Data((carrierHeader + stableID).utf8)
    }

    static func stableID(fromCarrierHeader data: Data) throws -> String {
        guard let text = String(bytes: data.prefix(while: { $0 != 0 }), encoding: .utf8),
              text.hasPrefix(carrierHeader) else {
            throw MTPMountContractError.invalidCarrier
        }
        let stableID = String(text.dropFirst(carrierHeader.count))
        guard validate(stableID: stableID) else { throw MTPMountContractError.invalidStableID }
        return stableID
    }

    private static var currentSigningIdentity: (identifier: String, team: String?) {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        if SecCodeCopySelf([], &code) == errSecSuccess,
           let code,
           SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
           let staticCode,
           SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
           let values = information as? [CFString: Any],
           let identifier = values[kSecCodeInfoIdentifier] as? String {
            return (identifier, values[kSecCodeInfoTeamIdentifier] as? String)
        }
        return (Bundle.main.bundleIdentifier ?? "com.example.mac-mtp", nil)
    }

    private static func signingRequirement(identifier: String) -> String {
        let base = "anchor apple generic and identifier \"\(identifier)\""
        guard let team = currentSigningIdentity.team, !team.isEmpty else { return base }
        return base + " and certificate leaf[subject.OU] = \"\(team)\""
    }
}

@objc protocol PrivilegedMountHelperProtocol {
    func mount(
        stableID: String,
        displayName: String,
        reply: @escaping @Sendable (String?) -> Void
    )
    func unmount(
        stableID: String,
        displayName: String,
        reply: @escaping @Sendable (String?) -> Void
    )
}

enum MTPMountContractError: LocalizedError {
    case invalidStableID
    case invalidDisplayName
    case invalidCarrier

    var errorDescription: String? {
        switch self {
        case .invalidStableID: "The device identifier is invalid."
        case .invalidDisplayName: "The device name is invalid."
        case .invalidCarrier: "The carrier does not contain a Mac MTP selector."
        }
    }
}
