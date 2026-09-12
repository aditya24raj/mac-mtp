import CryptoKit
import Foundation

enum MTPVolumeIdentity {
    static func make(for selector: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("macmtp-volume-v1:" + selector).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

enum MTPFSError {
    static func posix(_ code: POSIXErrorCode) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue))
    }

    static func bridge(_ error: any Error) -> NSError {
        if error is CancellationError { return posix(.ENXIO) }
        if let error = error as? POSIXError { return error as NSError }
        guard let error = error as? MTPBackendError else { return error as NSError }
        switch error {
        case .itemNotFound: return posix(.ENOENT)
        case .notAContainer: return posix(.ENOTDIR)
        case .contentsUnavailable: return posix(.EISDIR)
        // A folder whose objects could not all be accounted for is an I/O
        // failure, not an empty or missing folder. Finder retries it; a
        // truncated success would just look like the phone lost files.
        case .incompleteListing: return posix(.EIO)
        case .deviceUnavailable: return posix(.ENXIO)
        case .operationFailed: return posix(.EIO)
        }
    }
}
