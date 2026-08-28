import Foundation

/// Runs each block only after the one before it has finished.
///
/// Every File Provider domain operation this app performs has to be serialized
/// against every other one: adding a domain, removing one, and the reconcile
/// that does both suspend this actor in the middle, so two of them interleaved
/// can re-add the phone that a teardown is halfway through removing.
///
/// This replaces a flag and a polling loop that read the flag every 100 ms and
/// gave up after five seconds. The flag was the hazard: three call sites had to
/// remember to raise it, lower it in a `defer`, and check it first, and the
/// timeout turned "the previous operation is still going" into a failure a
/// person could see. Waiting is the correct answer to that, and it is what
/// chaining gives for free.
@MainActor
final class SerialGate {
    private var tail: Task<Void, Never>?

    /// Runs `work` once everything queued before it has finished, and returns
    /// when it has run.
    func run(_ work: @escaping @MainActor () async -> Void) async {
        let predecessor = tail
        let task = Task { @MainActor in
            await predecessor?.value
            await work()
        }
        tail = task
        await task.value
    }
}
