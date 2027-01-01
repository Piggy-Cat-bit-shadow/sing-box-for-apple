import Foundation

/// FIFO asynchronous gate for the whole Provider start transaction and the tail of an old stop.
///
/// NetworkExtension normally serializes lifecycle callbacks, but the Provider is an object reused
/// across sessions and its `startTunnel` suspends at several awaits. A second start must not enter
/// while the first is suspended: both would write the shared server, reporter and platform fields,
/// and a stale first task could later clear the successor's resources. This gate makes ownership
/// exclusive until the first start returns success or has completely unwound its failure.
///
/// A stop never waits for this gate. It marks its cleanup active on entry and clears that mark
/// only after the old server and platform resources are completely released. A later start waits
/// for both the previous start and any active stop cleanup. This closes the timeout teardown
/// path where the old server closes its Go Box after a reload released the service lock.
///
/// It is a small lock-protected continuation queue rather than an actor or a blocking semaphore:
/// callers suspend without occupying a thread, and release is synchronous so every exit path can
/// hand ownership to the next waiter without another await.
public final class ProviderStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var activeStops = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if busy || activeStops > 0 {
                waiters.append(continuation)
                lock.unlock()
            } else {
                busy = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    /// Hand ownership to the oldest waiter, or make the gate free. Idempotence is deliberately
    /// not promised: callers use one balanced `acquire`/`release` pair on every exit path.
    public func release() {
        lock.lock()
        if activeStops == 0, !waiters.isEmpty {
            let next = waiters.removeFirst()
            // Ownership passes directly to the waiter: busy remains true.
            lock.unlock()
            next.resume()
        } else {
            busy = false
            lock.unlock()
        }
    }

    /// Called on entry to Provider.stopTunnel before any cleanup can suspend or wait. Stops are
    /// independent of start ownership and never call `acquire()`.
    public func beginStopCleanup() {
        lock.lock()
        activeStops += 1
        lock.unlock()
    }

    /// Called once after the stop has released its own server/platform resources. Only when the
    /// last active stop is finished may a waiting start take ownership.
    public func endStopCleanup() {
        lock.lock()
        precondition(activeStops > 0, "unbalanced endStopCleanup")
        activeStops -= 1
        if !busy, activeStops == 0, !waiters.isEmpty {
            let next = waiters.removeFirst()
            busy = true
            lock.unlock()
            next.resume()
        } else {
            lock.unlock()
        }
    }
}
