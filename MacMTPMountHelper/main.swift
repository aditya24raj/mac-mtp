import Darwin
import Foundation

private enum Constants {
    static let serviceName = "com.example.mac-mtp.mount-helper"
    static let clientRequirement = "anchor apple generic and identifier \"com.example.mac-mtp\" and certificate leaf[subject.OU] = \"8YM8HDJD93\""
    static let stableIDPattern = #"^mtp-[0-9a-f]{16,64}$"#
    static let carrierDirectory = "/private/var/run/com.example.mac-mtp"
    static let carrierHeader = "MACMTP-CARRIER-V1\n"
    static let carrierSize: off_t = 1024 * 1024
    /// FSKit may need a few run-loop turns to release kernel vnode and block
    /// device references after an unmount request. Keep retries bounded so a
    /// genuinely busy volume still reports an error promptly.
    static let resourceBusyRetryDelays: [useconds_t] = [
        0, 100_000, 250_000, 500_000, 1_000_000, 2_000_000,
    ]
}

@objc private protocol PrivilegedMountHelperProtocol {
    func ping(reply: @escaping @Sendable (String?) -> Void)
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

private final class MountHelper: NSObject, PrivilegedMountHelperProtocol, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.example.mac-mtp.mount-helper.operations")
    private let requestingUID: uid_t
    private let requestingGID: gid_t

    init(requestingUID: uid_t, requestingGID: gid_t) {
        self.requestingUID = requestingUID
        self.requestingGID = requestingGID
    }

    func ping(reply: @escaping @Sendable (String?) -> Void) {
        reply(nil)
    }

    func mount(
        stableID: String,
        displayName: String,
        reply: @escaping @Sendable (String?) -> Void
    ) {
        queue.async {
            reply(Result { try self.mount(stableID: stableID, displayName: displayName) }
                .failureMessage)
        }
    }

    func unmount(
        stableID: String,
        displayName: String,
        reply: @escaping @Sendable (String?) -> Void
    ) {
        queue.async {
            reply(Result { try self.unmount(stableID: stableID, displayName: displayName) }
                .failureMessage)
        }
    }

    private func mount(stableID: String, displayName: String) throws {
        let mountPoint = try validatedMountPoint(stableID: stableID, displayName: displayName)
        try run("/bin/mkdir", arguments: ["-p", mountPoint])
        try verifyMountPointDirectory(mountPoint)
        guard chown(mountPoint, requestingUID, requestingGID) == 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }

        // mount(8) in macOS 26.5 always represents its `special` argument as
        // an FSBlockDeviceResource, even when an FSKit module declares a
        // generic URL scheme. Give it a tiny read-only carrier disk whose
        // header contains the actual MTP selector instead of passing the
        // selector URL and having fskitd try to open it as a BSD disk name.
        let carrier = try attachCarrier(stableID: stableID)
        do {
            try mountCarrier(carrier.device, at: mountPoint)
        } catch {
            try? run("/usr/bin/hdiutil", arguments: ["detach", carrier.device])
            try? removeCarrier(at: carrier.imagePath)
            throw error
        }
    }

    private func mountCarrier(_ device: String, at mountPoint: String) throws {
        do {
            // Finder learns about volumes from Disk Arbitration. A direct
            // mount(8) call creates a perfectly usable VFS mount, but it can
            // be absent from Finder's Locations section until Finder happens
            // to resolve the path itself. Let Disk Arbitration own the normal
            // path so it publishes the volume to the rest of the system.
            try runAsRequestingUser(
                "/usr/sbin/diskutil",
                arguments: ["mount", "readOnly", "-mountPoint", mountPoint, device]
            )
        } catch {
            // Disk Arbitration support for FSKit shipped incrementally. Keep
            // the targeted mount frontend as a compatibility path on systems
            // where Disk Arbitration does not ask this module to probe the
            // carrier. The host app subsequently nudges DA to resolve it.
            if isMounted(at: mountPoint) { return }
            try runAsRequestingUser(
                "/sbin/mount",
                arguments: ["-F", "-t", "macmtp", "-o", "rdonly", device, mountPoint]
            )
        }
    }

    private func unmount(stableID: String, displayName: String) throws {
        let mountPoint = try validatedMountPoint(stableID: stableID, displayName: displayName)
        let carrierDevice = try verifyMountedVolume(mountPoint, stableID: stableID)
        do {
            try runAsRequestingUser("/sbin/umount", arguments: [mountPoint])
        } catch let error as HelperError where error.isResourceBusy {
            // FSKit can retain kernel-side vnode references after every user
            // process has released the volume. In that state a normal umount
            // returns EBUSY before the extension receives its unmount or
            // deactivate callbacks. This filesystem is always mounted
            // read-only, so a narrowly scoped forced retry cannot discard
            // pending writes and lets FSKit run its teardown path.
            try retryingResourceBusy {
                try runAsRequestingUser("/sbin/umount", arguments: ["-f", mountPoint])
            }
        }
        do {
            try retryingResourceBusy {
                try run("/usr/bin/hdiutil", arguments: ["detach", carrierDevice])
            }
        } catch let error as HelperError where error.isResourceBusy {
            // The filesystem is gone and the carrier is read-only. A forced
            // detach is therefore safe if DiskImages retains its reference
            // beyond the bounded grace period above.
            try run("/usr/bin/hdiutil", arguments: ["detach", "-force", carrierDevice])
        }
        try removeCarrier(at: carrierImagePath(stableID: stableID))
    }

    private func retryingResourceBusy(_ operation: () throws -> Void) throws {
        var lastError: HelperError?
        for delay in Constants.resourceBusyRetryDelays {
            if delay > 0 { usleep(delay) }
            do {
                try operation()
                return
            } catch let error as HelperError where error.isResourceBusy {
                lastError = error
            }
        }
        throw lastError ?? HelperError.system("Resource busy")
    }

    private func attachCarrier(stableID: String) throws -> (device: String, imagePath: String) {
        let imagePath = carrierImagePath(stableID: stableID)
        try prepareCarrierDirectory()
        try detachCarrierIfAttached(imagePath: imagePath)
        try removeCarrier(at: imagePath)
        try createCarrier(at: imagePath, stableID: stableID)

        do {
            let output = try runAsRequestingUserCapturing(
                "/usr/bin/hdiutil",
                arguments: [
                    "attach", "-nomount", "-readonly",
                    "-imagekey", "diskimage-class=CRawDiskImage",
                    "-plist", imagePath,
                ]
            )
            guard let device = Self.wholeDiskDevice(from: output) else {
                throw HelperError.system("The carrier disk did not report a BSD device.")
            }
            return (device, imagePath)
        } catch {
            try? removeCarrier(at: imagePath)
            throw error
        }
    }

    private func prepareCarrierDirectory() throws {
        try run("/bin/mkdir", arguments: ["-p", Constants.carrierDirectory])
        var info = stat()
        guard lstat(Constants.carrierDirectory, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == 0
        else {
            throw HelperError.system("The carrier directory is not a root-owned directory.")
        }
        // The carrier file is owned by the requesting user so DiskImages can
        // attach it in that user's session. Only allow directory traversal;
        // listing and mutation remain root-only.
        guard chmod(
            Constants.carrierDirectory,
            S_IRWXU | S_IXGRP | S_IXOTH
        ) == 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
    }

    private func createCarrier(at path: String, stableID: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        guard fchown(descriptor, requestingUID, requestingGID) == 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }

        let payload = Data((Constants.carrierHeader + stableID).utf8)
        let wroteAll = payload.withUnsafeBytes { buffer -> Bool in
            guard var address = buffer.baseAddress else { return payload.isEmpty }
            var remaining = buffer.count
            while remaining > 0 {
                let count = write(descriptor, address, remaining)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                remaining -= count
                address = address.advanced(by: count)
            }
            return true
        }
        guard wroteAll, ftruncate(descriptor, Constants.carrierSize) == 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
    }

    private func detachCarrierIfAttached(imagePath: String) throws {
        let output = try runCapturing("/usr/bin/hdiutil", arguments: ["info", "-plist"])
        guard let device = Self.attachedWholeDisk(forImageAt: imagePath, from: output) else {
            return
        }
        try run("/usr/bin/hdiutil", arguments: ["detach", device])
    }

    private func removeCarrier(at path: String) throws {
        guard unlink(path) == 0 || errno == ENOENT else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
    }

    private func carrierImagePath(stableID: String) -> String {
        "\(Constants.carrierDirectory)/\(stableID).img"
    }

    private func validatedMountPoint(stableID: String, displayName: String) throws -> String {
        guard stableID.range(of: Constants.stableIDPattern, options: .regularExpression) != nil else {
            throw HelperError.invalidRequest("The device identifier is invalid.")
        }
        let safeName = displayName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeName.isEmpty, safeName.utf8.count <= 120 else {
            throw HelperError.invalidRequest("The device name is invalid.")
        }
        return "/Volumes/Mac MTP - \(safeName)"
    }

    private func verifyMountPointDirectory(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw HelperError.invalidRequest("The mount point is not a directory.")
        }
        guard info.st_uid == 0 || info.st_uid == requestingUID else {
            throw HelperError.invalidRequest("The mount point has an unexpected owner.")
        }
    }

    private func verifyMountedVolume(_ path: String, stableID: String) throws -> String {
        var mountBuffer: UnsafeMutablePointer<statfs>?
        let mountCount = getmntinfo(&mountBuffer, MNT_NOWAIT)
        guard mountCount > 0, let mountBuffer else {
            throw HelperError.system("Could not read the mounted-volume table.")
        }
        guard let info = (0..<Int(mountCount))
            .lazy
            .map({ mountBuffer[$0] })
            .first(where: { fileSystemString($0.f_mntonname) == path })
        else {
            throw HelperError.invalidRequest("The requested volume is not mounted.")
        }
        let mountedOn = fileSystemString(info.f_mntonname)
        let mountedFrom = fileSystemString(info.f_mntfromname)
        let fileSystemType = fileSystemString(info.f_fstypename)
        guard mountedOn == path,
              fileSystemType == "macmtp",
              mountedFrom.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil
        else {
            throw HelperError.invalidRequest(
                "The requested path is not the expected Mac MTP volume."
            )
        }
        let imagePath = carrierImagePath(stableID: stableID)
        let attachments = try runCapturing("/usr/bin/hdiutil", arguments: ["info", "-plist"])
        guard Self.attachedWholeDisk(forImageAt: imagePath, from: attachments) == mountedFrom else {
            throw HelperError.invalidRequest(
                "The mounted carrier does not match this MTP device."
            )
        }
        try verifyCarrierImage(imagePath, stableID: stableID)
        return mountedFrom
    }

    private func verifyCarrierImage(_ path: String, stableID: String) throws {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }

        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        guard count >= 0 else {
            throw HelperError.system(String(cString: strerror(errno)))
        }
        let expected = Data((Constants.carrierHeader + stableID).utf8)
        guard count >= expected.count, Data(bytes.prefix(expected.count)) == expected else {
            throw HelperError.invalidRequest("The mounted carrier does not match this MTP device.")
        }
    }

    private static func wholeDiskDevice(from plistData: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let dictionary = plist as? [String: Any],
              let entities = dictionary["system-entities"] as? [[String: Any]]
        else { return nil }
        return entities.lazy
            .compactMap { $0["dev-entry"] as? String }
            .first { $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil }
    }

    private static func attachedWholeDisk(forImageAt imagePath: String, from plistData: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let dictionary = plist as? [String: Any],
              let images = dictionary["images"] as? [[String: Any]]
        else { return nil }
        guard let image = images.first(where: {
            ($0["image-path"] as? String) == imagePath
                || ($0["image-alias"] as? String) == imagePath
        }), let entities = image["system-entities"] as? [[String: Any]] else {
            return nil
        }
        return entities.lazy
            .compactMap { $0["dev-entry"] as? String }
            .first { $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil }
    }

    private func fileSystemString<T>(_ value: T) -> String {
        var value = value
        return withUnsafePointer(to: &value) { pointer in
            pointer.withMemoryRebound(
                to: CChar.self,
                capacity: MemoryLayout<T>.size
            ) { String(cString: $0) }
        }
    }

    private func isMounted(at path: String) -> Bool {
        var mountBuffer: UnsafeMutablePointer<statfs>?
        let mountCount = getmntinfo(&mountBuffer, MNT_NOWAIT)
        guard mountCount > 0, let mountBuffer else { return false }
        return (0..<Int(mountCount)).contains {
            fileSystemString(mountBuffer[$0].f_mntonname) == path
        }
    }

    /// FSKit extension registrations belong to a login user. Running mount as
    /// root makes fskitd query root's empty extension registry, so enter the
    /// caller's bootstrap session and credentials before invoking it. All
    /// executable paths and arguments remain fixed or strictly validated.
    private func runAsRequestingUser(_ executable: String, arguments: [String]) throws {
        _ = try runAsRequestingUserCapturing(executable, arguments: arguments)
    }

    private func runAsRequestingUserCapturing(
        _ executable: String,
        arguments: [String]
    ) throws -> Data {
        guard requestingUID != 0 else {
            throw HelperError.invalidRequest("A root login session cannot mount this extension.")
        }
        return try runCapturing(
            "/bin/launchctl",
            arguments: [
                "asuser", String(requestingUID),
                "/usr/bin/sudo", "-n",
                "-u", "#\(requestingUID)",
                "-g", "#\(requestingGID)",
                "--", executable,
            ] + arguments
        )
    }

    private func run(_ executable: String, arguments: [String]) throws {
        _ = try runCapturing(executable, arguments: arguments)
    }

    private func runCapturing(_ executable: String, arguments: [String]) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw HelperError.system(
                detail.isEmpty ? "The mount helper failed with status \(process.terminationStatus)." : detail
            )
        }
        return data
    }
}

private enum HelperError: LocalizedError {
    case invalidRequest(String)
    case system(String)

    var isResourceBusy: Bool {
        guard case .system(let message) = self else { return false }
        return message.localizedCaseInsensitiveContains("resource busy")
    }

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let message), .system(let message): message
        }
    }
}

private extension Result where Success == Void, Failure == any Error {
    var failureMessage: String? {
        switch self {
        case .success: nil
        case .failure(let error): error.localizedDescription
        }
    }
}

private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        let helper = MountHelper(
            requestingUID: connection.effectiveUserIdentifier,
            requestingGID: connection.effectiveGroupIdentifier
        )
        connection.exportedInterface = NSXPCInterface(with: PrivilegedMountHelperProtocol.self)
        connection.exportedObject = helper
        connection.activate()
        return true
    }
}

@main
private enum MountHelperMain {
    static func main() {
        let delegate = ListenerDelegate()
        let listener = NSXPCListener(machServiceName: Constants.serviceName)
        listener.setConnectionCodeSigningRequirement(Constants.clientRequirement)
        listener.delegate = delegate
        listener.activate()
        dispatchMain()
    }
}
