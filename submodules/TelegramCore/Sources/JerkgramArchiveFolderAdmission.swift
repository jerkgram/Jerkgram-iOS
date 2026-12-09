import Foundation

/// A queued Postbox transaction cannot be cancelled by disposing its signal.
/// Time out only before the closure admits itself; an admitted mutation must
/// finish before the archive lease can be released.
public final class JerkgramArchiveFolderAdmission: @unchecked Sendable {
    private enum State: Equatable { case pending, executing, finished, cancelled }
    private let lock = NSLock()
    private var state = State.pending

    public init() {}

    public func cancelBeforeExecution() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == .pending else { return false }
        state = .cancelled
        return true
    }

    func execute<T>(_ body: () -> T) -> T? {
        lock.lock()
        guard state == .pending else { lock.unlock(); return nil }
        state = .executing
        lock.unlock()
        defer { lock.lock(); state = .finished; lock.unlock() }
        return body()
    }
}

