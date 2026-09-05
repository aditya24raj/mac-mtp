import Foundation

enum PrivilegedMountHelperConstants {
    static let serviceName = "com.example.mac-mtp.mount-helper"
    static let helperRequirement = "anchor apple generic and identifier \"com.example.mac-mtp.mount-helper\" and certificate leaf[subject.OU] = \"8YM8HDJD93\""
}

@objc protocol PrivilegedMountHelperProtocol {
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

enum PrivilegedMountHelperError: LocalizedError, Sendable {
    case unavailable(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail):
            "The Mac MTP privileged mount helper is not installed or reachable. Install the Mac MTP helper package, then try again. (\(detail))"
        case .operationFailed(let message):
            message
        }
    }
}

/// Client for the root launch daemon installed by Mac MTP's signed package.
/// Both peers enforce code-signing requirements before exposing any methods.
final class PrivilegedMountHelperClient: @unchecked Sendable {
    func ping() async throws {
        try await request { proxy, reply in proxy.ping(reply: reply) }
    }

    func mount(stableID: String, displayName: String) async throws {
        try await request { proxy, reply in
            proxy.mount(stableID: stableID, displayName: displayName, reply: reply)
        }
    }

    func unmount(stableID: String, displayName: String) async throws {
        try await request { proxy, reply in
            proxy.unmount(stableID: stableID, displayName: displayName, reply: reply)
        }
    }

    private func request(
        _ body: @escaping (
            PrivilegedMountHelperProtocol,
            @escaping @Sendable (String?) -> Void
        ) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let gate = HelperReplyGate(continuation: continuation)
            let connection = NSXPCConnection(
                machServiceName: PrivilegedMountHelperConstants.serviceName,
                options: .privileged
            )
            let connectionBox = HelperConnectionBox(connection)
            connection.remoteObjectInterface = NSXPCInterface(
                with: PrivilegedMountHelperProtocol.self
            )
            connection.setCodeSigningRequirement(
                PrivilegedMountHelperConstants.helperRequirement
            )
            connection.interruptionHandler = {
                gate.finish(.failure(.unavailable("The helper connection was interrupted.")))
            }
            connection.invalidationHandler = {
                gate.finish(.failure(.unavailable("The helper connection is unavailable.")))
            }
            connection.activate()

            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                gate.finish(.failure(.unavailable(error.localizedDescription)))
                connectionBox.connection.invalidate()
            }) as? PrivilegedMountHelperProtocol else {
                gate.finish(.failure(.unavailable("Could not create the helper connection.")))
                connection.invalidate()
                return
            }

            body(proxy) { message in
                if let message {
                    gate.finish(.failure(.operationFailed(message)))
                } else {
                    gate.finish(.success(()))
                }
                connectionBox.connection.invalidate()
            }
        }
    }
}

private final class HelperConnectionBox: @unchecked Sendable {
    let connection: NSXPCConnection

    init(_ connection: NSXPCConnection) {
        self.connection = connection
    }
}

private final class HelperReplyGate: @unchecked Sendable {
    typealias ResultType = Result<Void, PrivilegedMountHelperError>

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    init(continuation: CheckedContinuation<Void, any Error>) {
        self.continuation = continuation
    }

    func finish(_ result: ResultType) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(with: result.mapError { $0 as any Error })
    }
}
