import FileProvider
import Foundation

struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

/// Tracks unstructured callback tasks so File Provider cancellation and
/// extension/enumerator invalidation reach the underlying async operation.
final class ProviderTaskRegistry: @unchecked Sendable {
    final class Token: @unchecked Sendable {
        fileprivate let id = UUID()

        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var isCancelled = false

        func install(_ task: Task<Void, Never>) {
            let shouldCancel = lock.withLock {
                if isCancelled {
                    return true
                }
                self.task = task
                return false
            }

            if shouldCancel {
                task.cancel()
            }
        }

        func cancel() {
            let task = lock.withLock {
                isCancelled = true
                let task = self.task
                self.task = nil
                return task
            }
            task?.cancel()
        }

        fileprivate func complete() {
            lock.withLock {
                task = nil
            }
        }
    }

    private let lock = NSLock()
    private var tokens: [UUID: Token] = [:]
    private var isInvalidated = false

    func begin() -> Token? {
        lock.withLock {
            guard !isInvalidated else { return nil }
            let token = Token()
            tokens[token.id] = token
            return token
        }
    }

    func finish(_ token: Token) {
        _ = lock.withLock {
            tokens.removeValue(forKey: token.id)
        }
        token.complete()
    }

    func invalidate() {
        let activeTokens = lock.withLock {
            isInvalidated = true
            let activeTokens = Array(tokens.values)
            tokens.removeAll()
            return activeTokens
        }
        activeTokens.forEach { $0.cancel() }
    }
}

enum FileProviderSupport {
    static func noSuchItem(_ identifier: NSFileProviderItemIdentifier) -> NSError {
        NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
    }

    static func unsupported(_ description: String) -> NSError {
        NSError(
            domain: NSCocoaErrorDomain,
            code: NSFeatureUnsupportedError,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }

    static func cannotSynchronize(
        _ identifier: NSFileProviderItemIdentifier,
        description: String
    ) -> NSError {
        NSError(
            domain: NSFileProviderErrorDomain,
            code: NSFileProviderError.cannotSynchronize.rawValue,
            userInfo: [
                NSFileProviderErrorItemKey: identifier,
                NSLocalizedDescriptionKey: description,
            ]
        )
    }

    /// The name is taken. Handing back the item already sitting there lets the
    /// system resolve the collision itself by bouncing one of the two aside.
    static func collision(with item: any NSFileProviderItem) -> NSError {
        NSError.fileProviderErrorForCollision(with: item)
    }

    static var cancelled: NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
    }

    static func bridge(
        _ error: any Error,
        itemIdentifier: NSFileProviderItemIdentifier
    ) -> NSError {
        if error is CancellationError {
            return cancelled
        }

        if let backendError = error as? MTPBackendError {
            switch backendError {
            case .itemNotFound:
                return noSuchItem(itemIdentifier)
            case .notAContainer, .contentsUnavailable:
                return unsupported(backendError.localizedDescription)
            case .contentGenerationFailed:
                break
            case .nameInUse:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.filenameCollision.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: backendError.localizedDescription]
                )
            case .containerNotEmpty:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.directoryNotEmpty.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: backendError.localizedDescription]
                )
            case .writeUnsupported:
                return unsupported(backendError.localizedDescription)
            case .deviceUnavailable, .operationFailed:
                return cannotSynchronize(
                    itemIdentifier,
                    description: backendError.localizedDescription
                )
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSFileProviderErrorDomain || nsError.domain == NSCocoaErrorDomain {
            return nsError
        }

        return NSError(
            domain: NSCocoaErrorDomain,
            code: NSXPCConnectionReplyInvalid,
            userInfo: [NSUnderlyingErrorKey: error]
        )
    }
}
