import Foundation

/// Decides whether a tunnel-failure report may end the current tunnel session (HK-P1-03).
///
/// # What reports, and why the platform still needs a rule
///
/// The core reports the first unexpected exit of a TUN stack through
/// `LibboxTunFailureReporterProtocol.ReportTunFailure`. The Go side already guarantees that a
/// report belongs to the currently published tunnel generation and that one generation produces
/// at most one report (`tunnelGeneration.claim`). What the Go side cannot see is the platform's
/// own lifecycle:
///
///   * a report can still be in flight when the user (or the system) stops the tunnel. Cancelling
///     the session then would turn an orderly stop into a reported failure, and the system would
///     show an error for something the user asked for;
///   * a provider process can serve a new session after a stop. A late report from the previous
///     session must not cancel the new one;
///   * the Go contract is "at most once per tunnel generation", but the platform binds the
///     reporter once per session. A second generation within the same session (a reload) is the
///     same reporter, so the platform's rule has to be the one that keeps a single cancel.
///
/// # The rule
///
/// A session number is allocated by `beginSession()`; `beginStop()` marks the no-report window;
/// `decide(session:)` forwards exactly one report per live session and drops everything else,
/// saying why. `cancelTunnelWithError` is then called for `.cancel` only. The core never restarts
/// the tunnel on its own; the next start remains the NetworkExtension's On-Demand decision, which
/// is what "the existing client lifecycle owns the restart" means in practice.
///
/// The decisions are a value type with no platform imports, so the failure matrix - one report,
/// duplicate and concurrent reports, a report after an active stop, a report from an old session,
/// and a report after a restart - is driven directly by `Tests/HakoTunnelTakeover`.
public struct TunnelFailureTakeover {
    public enum Decision: Equatable {
        /// The first report of the live session: the tunnel may be cancelled with this reason.
        case cancel
        /// The report names a session that is no longer current. Nothing may happen.
        case dropStaleSession
        /// The session is stopping. An active stop is silent by contract.
        case dropStopping
        /// The live session already cancelled the tunnel with a reason.
        case dropAlreadyReported
    }

    /// The identifier of the current session. Zero means "no session has begun yet".
    public private(set) var session: UInt64 = 0

    private var isStopping = true
    private var hasReported = false

    public init() {}

    /// Opens a new session, invalidating every report that names the previous one.
    ///
    /// The number is monotonic for the life of the process. User-facing code never shows it; it
    /// only has to differ from every earlier session.
    public mutating func beginSession() -> UInt64 {
        session &+= 1
        isStopping = false
        hasReported = false
        return session
    }

    /// Marks the current session as stopping. Reports from here on are dropped.
    ///
    /// Idempotent, and legal before any session: a stop that arrives before the first start must
    /// not make the first report cancel anything.
    public mutating func beginStop() {
        isStopping = true
    }

    /// Decides what one report may do.
    ///
    /// - Parameter reportedSession: the session the reporter was created for, not the session
    ///   that is current when the report arrives. That difference is exactly what makes a late
    ///   report identifiable.
    public mutating func decide(session reportedSession: UInt64) -> Decision {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        if isStopping {
            return .dropStopping
        }
        if hasReported {
            return .dropAlreadyReported
        }
        hasReported = true
        return .cancel
    }
}

/// The thread-safe face of `TunnelFailureTakeover`.
///
/// The reporter callback runs on the goroutine that observed the engine exit while a stop can
/// start on the NetworkExtension's queue and a start on the provider's task, so the decision has
/// to be serialised. The lock covers the decision only: the caller makes the platform call after
/// it returns, so no NetworkExtension API is ever invoked with this lock held.
public final class TunnelFailureGate {
    private let lock = NSLock()
    private var takeover = TunnelFailureTakeover()

    public init() {}

    public func beginSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginSession()
    }

    public func beginStop() {
        lock.lock()
        defer { lock.unlock() }
        takeover.beginStop()
    }

    public func decide(session: UInt64) -> TunnelFailureTakeover.Decision {
        lock.lock()
        defer { lock.unlock() }
        return takeover.decide(session: session)
    }

    /// The session a resource created now belongs to.
    ///
    /// The PacketFlow bridge captures this when it is started, so a bridge left over from a
    /// previous session cannot report into the current one.
    public func currentSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.session
    }
}
