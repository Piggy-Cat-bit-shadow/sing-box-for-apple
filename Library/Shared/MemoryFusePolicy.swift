import Foundation
import Dispatch

/// iOS-only memory-fuse policy shared by the packet tunnel and containing app.
///
/// The Go core owns the physical-footprint threshold and the decision to report a fuse.
/// Swift owns only the current tunnel session: an atomic terminal gate, the fixed error and
/// the best-effort system notice. There is deliberately no cross-start record or recovery
/// credential: every new `startTunnel` starts with full automatic protection.
public enum MemoryFusePolicy {
    /// Release switch for the iOS-only fuse. Protection is automatic whenever the iOS tunnel
    /// extension runs; there is no user-facing enable action or recovery mode.
    public static let consumerIntegrationEnabled = true
    public static let errorDomain = "JiejieBox.MemoryFuse"
    public static let errorCode = 1

    public static let localizedDescription =
        "JiejieBox stopped this VPN connection because memory use reached the safety limit. You can reconnect directly."

    /// Fixed NSError contract consumed by NetworkExtension and shown by the system.
    public static func terminalError() -> NSError {
        NSError(domain: errorDomain, code: errorCode, userInfo: [
            NSLocalizedDescriptionKey: localizedDescription,
        ])
    }
}

/// The one user-facing wording shared by the extension's immediate local notification and the
/// terminating error. A fuse stops this session only; it never pauses a later connection.
public enum MemoryFuseSystemNoticeText {
    public static let fuseTitle = "VPN stopped to protect memory"
    public static let directTrafficWarning =
        "The VPN is disconnected. Traffic may go directly to the internet until you reconnect."

    public static func fuseBody(footprintBytes: UInt64?) -> String {
        let detail: String
        if let bytes = footprintBytes, bytes > 0 {
            detail = "JiejieBox stopped this VPN connection because memory use reached its safety limit (\(bytes / (1024 * 1024)) MiB). You can reconnect directly."
        } else {
            detail = "JiejieBox stopped this VPN connection because memory use reached its safety limit. You can reconnect directly."
        }
        return detail + "\n\n" + directTrafficWarning
    }
}

/// Optional platform-side reporter contract matching libbox `IOSMemoryFuseReporter` REV5.
/// Gomobile's generated lowercase witnesses are `bindIOSMemoryFuseGeneration(_:)` (zero unbinds)
/// and `reportIOSMemoryFuse(_:_:)`. It is deliberately distinct from the TUN-failure reporter and
/// never uses a string reason. Only the generated conformance in ExtensionProvider exposes it to
/// libbox; the pure host harness uses a same-shape mock protocol.
public final class MemoryFuseReporter: @unchecked Sendable {
    public typealias BindSink = (_ session: UInt64, _ generation: Int64) -> Void
    public typealias ReportSink = (_ session: UInt64, _ generation: Int64, _ footprintBytes: UInt64) -> Bool
    private let bindSink: BindSink
    private let sink: ReportSink
    public let session: UInt64

    public init(session: UInt64, bindSink: @escaping BindSink, sink: @escaping ReportSink) {
        self.session = session
        self.bindSink = bindSink
        self.sink = sink
    }

    /// Unified Swift/Go contract: before the new Go Service samples, the bridge binds the
    /// single published tunnel generation that the Go wrapper snapshotted. Zero unbinds while a
    /// replacement is being prepared. This is a distinct lifecycle callback, not Report data.
    public func bindIOSMemoryFuseGeneration(_ generation: Int64) {
        bindSink(session, generation)
    }

    /// Fixed numeric callback. It performs no logging, snapshot or notification authorization;
    /// the gate owns the one terminal decision. True acknowledges that this session accepted the
    /// terminal event; false tells Go to retain it for an explicit reannouncement.
    public func reportIOSMemoryFuse(_ generation: Int64, _ footprintBytes: Int64) -> Bool {
        sink(session, generation, footprintBytes > 0 ? UInt64(footprintBytes) : 0)
    }
}

/// Atomic terminal winner captured under the same lock as the fuse decision. The provider uses
/// these captured values without rereading mutable session state after cancellation.
public struct MemoryFuseTerminalClaim: Equatable, Sendable {
    public let session: UInt64
    public let generation: Int64
    public let footprintBytes: UInt64
    public let cancelEstablishedTunnel: Bool
}

/// Immediate in-process fuse gate for one Provider. A new tunnel session always clears the old
/// terminal state and gets full protection again. Only the short interval in which an established
/// tunnel is being cancelled is serialized against a successor `beginSession()`.
public final class MemoryFuseTerminalGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var session: UInt64 = 0
    private var generation: Int64?
    private var stopping = true
    private var fused = false
    private var startPublished = false
    private var terminalFootprintBytes: UInt64?
    private var terminalCancellationPending = false
    private var queuedCancelClaimed = false
    private var queuedCancelCompleted = false
    private var stopBegan = false
    private var stopCompleted = false
    private var sessionWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastFusedSession: UInt64?

    public init() {}

    /// Start a new tunnel session. If an established tunnel's terminal claim is still issuing its
    /// cancellation, wait for only that short boundary so the old cancellation cannot hit the
    /// successor. No persistent state is consulted or written.
    public func beginSession() -> UInt64 {
        condition.lock()
        while terminalCancellationPending {
            condition.wait()
        }
        let current = startNewSessionLocked()
        condition.unlock()
        return current
    }

    /// Async production entry: a successor suspends here without occupying a thread while the old
    /// established session finishes BOTH its NetworkExtension cancel and its stop cleanup.
    public func beginSessionWhenReady() async -> UInt64 {
        while true {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                condition.lock()
                if terminalCancellationPending {
                    sessionWaiters.append(continuation)
                    condition.unlock()
                } else {
                    condition.unlock()
                    continuation.resume()
                }
            }
            if let current = takeReadySession() { return current }
        }
    }

    /// Synchronous lock scope kept outside the async function: Swift 6 rejects direct NSLock use
    /// in an async lexical context even though this section never suspends.
    private func takeReadySession() -> UInt64? {
        condition.lock(); defer { condition.unlock() }
        guard !terminalCancellationPending else { return nil }
        return startNewSessionLocked()
    }

    private func startNewSessionLocked() -> UInt64 {
        session &+= 1
        generation = nil
        stopping = false
        fused = false
        startPublished = false
        terminalFootprintBytes = nil
        queuedCancelClaimed = false
        queuedCancelCompleted = false
        stopBegan = false
        stopCompleted = false
        return session
    }

    /// Called by the generated bridge's BindIOSMemoryFuseGeneration callback before sampling.
    /// Zero is the explicit unbind/arming-in-progress sentinel.
    @discardableResult
    public func bindExpectedGeneration(session expected: UInt64, generation newGeneration: Int64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard expected == session, !stopping else { return false }
        if newGeneration <= 0 {
            generation = nil
            return true
        }
        guard !fused else { return false }
        generation = newGeneration
        return true
    }

    public func isFused(session expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return expected == session && fused
    }

    public func isCurrentSession(_ expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return expected == session
    }

    /// True for the current fused session and for its immediate predecessor while an old start is
    /// still unwinding after a new session began. Only the old start's own terminal checks use
    /// this; reports and stop calls still match the current session exclusively.
    public func wasFused(session expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return expected == session ? fused : expected == lastFusedSession
    }

    /// Acknowledges a retry of the one event this exact terminal claim already accepted.
    public func acknowledgesTerminal(session reportedSession: UInt64, generation reportedGeneration: Int64,
                                     footprintBytes: UInt64) -> Bool
    {
        condition.lock(); defer { condition.unlock() }
        guard reportedSession == session, fused, footprintBytes > 0,
              generation == reportedGeneration, let terminalFootprintBytes
        else { return false }
        return footprintBytes == terminalFootprintBytes
    }

    /// Marks this session as stopping so a later report cannot cancel a newer session or turn a
    /// user stop into a fuse. A new `beginSession` is always allowed after the current stop begins.
    @discardableResult
    public func beginStop(session expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard expected == session else { return false }
        stopping = true
        startPublished = false
        stopBegan = true
        return true
    }

    /// Claims the one terminal fuse for this session. An already-established tunnel sets a short
    /// cancellation-pending boundary: `finishTerminalCancellation` must be called only after the
    /// NetworkExtension cancel call has been issued. During that interval a successor session waits.
    public func claimTerminal(session reportedSession: UInt64, generation reportedGeneration: Int64,
                              footprintBytes: UInt64) -> MemoryFuseTerminalClaim?
    {
        condition.lock(); defer { condition.unlock() }
        guard reportedSession == session, !stopping, !fused, footprintBytes > 0,
              let generation, generation == reportedGeneration
        else { return nil }
        let cancelEstablishedTunnel = startPublished
        fused = true
        stopping = true
        startPublished = false
        terminalFootprintBytes = footprintBytes
        lastFusedSession = reportedSession
        terminalCancellationPending = cancelEstablishedTunnel
        queuedCancelClaimed = false
        queuedCancelCompleted = false
        stopBegan = false
        stopCompleted = false
        return MemoryFuseTerminalClaim(
            session: reportedSession,
            generation: reportedGeneration,
            footprintBytes: footprintBytes,
            cancelEstablishedTunnel: cancelEstablishedTunnel
        )
    }

    /// Atomically lets the queued cancel run only if no ordinary stop already took over.
    public func claimQueuedCancel(session expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard expected == session, terminalCancellationPending,
              !queuedCancelClaimed, !queuedCancelCompleted, !stopBegan
        else { return false }
        queuedCancelClaimed = true
        return true
    }

    /// Marks the queued NetworkExtension cancel as returned. A successor remains fenced until the
    /// resulting stop cleanup also completes.
    public func completeQueuedCancel(session expected: UInt64) {
        condition.lock()
        if expected == session, queuedCancelClaimed, !queuedCancelCompleted {
            queuedCancelCompleted = true
            releaseSuccessorIfBothDoneLocked()
        }
        condition.unlock()
    }

    /// Marks this session's complete stop cleanup. If the queued cancel was never claimed, a normal
    /// stop won: the pending old cancel is revoked atomically by clearing the fence here and its
    /// later claim returns false. If a cancel was already claimed, it must complete first.
    public func completeStopCleanup(session expected: UInt64) {
        condition.lock()
        if expected == session {
            stopCompleted = true
            releaseSuccessorIfBothDoneLocked()
        }
        condition.unlock()
    }

    private func releaseSuccessorIfBothDoneLocked() {
        guard terminalCancellationPending, stopCompleted,
              !queuedCancelClaimed || queuedCancelCompleted
        else { return }
        terminalCancellationPending = false
        condition.broadcast()
        let waiters = sessionWaiters
        sessionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Pure-gate test helper: simulates both the cancel and stop cleanup having finished. Production
    /// uses `claimQueuedCancel` / `completeQueuedCancel` / `completeStopCleanup` separately.
    public func finishTerminalCancellation(session expected: UInt64) {
        condition.lock()
        if expected == session, terminalCancellationPending {
            queuedCancelClaimed = true
            queuedCancelCompleted = true
            stopCompleted = true
            releaseSuccessorIfBothDoneLocked()
        }
        condition.unlock()
    }

    /// Marks the start as established before its success is returned. If a fuse already won,
    /// this fails and the caller throws the same fixed error instead of announcing readiness.
    public func markStartPublished(session expected: UInt64) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard expected == session, !stopping, !fused else { return false }
        startPublished = true
        return true
    }
}
