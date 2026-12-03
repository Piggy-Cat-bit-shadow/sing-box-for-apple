import Foundation

/// Decides whether a tunnel-failure report may end the current service instance (HK-P1-03).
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
///   * a network-settings rebuild stops the service and starts a new one **inside the same
///     session** (`performApply(reinstallsPlatformSettings: true)`). The rebuilt service is live
///     and must be able to report once; a session-wide "stopping" latch would silence it forever
///     (the HK-P1-03-R2 counterexample);
///   * a platform PacketFlow bridge is created per TUN open. A bridge left over from an earlier
///     open must not cancel the one that replaced it.
///
/// # The rule
///
/// Three identities, each with one job:
///
///   * `session` - allocated by `beginSession()` for one NetworkExtension session. A report that
///     names an older session is stale.
///   * `serviceGeneration` - re-armed by `beginServiceRestart` for the service instance that is
///     about to run. That call is what a successful (or in-flight) rebuild uses to reopen the
///     gate; it also resets "already reported", so the new service gets its own one report.
///   * `platformGeneration` - allocated for each PacketFlow bridge and retired by every stop. The
///     Go layer filters stale tunnel generations itself, but a platform bridge is invisible to it,
///     so its own generation is checked here.
///
/// A stop does not bump the service generation: it sets `isStopping`, retires the platform
/// generations, and returns the token a start attempt compares. If a stop arrived after the
/// attempt captured its token, `beginServiceRestart` refuses to re-open the gate - the stop wins,
/// and every report stays silent.
///
/// The rule is a value type with no platform imports, so the matrix - one report, duplicate and
/// concurrent reports, a report after an active stop, a report from an old session or an old
/// bridge, and **a successful rebuild followed by a new report** - is driven directly by
/// `Tests/HakoTunnelTakeover`.
public struct TunnelFailureTakeover {
    public enum Decision: Equatable {
        /// The first report of the live service: the tunnel may be cancelled with this reason.
        case cancel
        /// The report names a session that is no longer current. Nothing may happen.
        case dropStaleSession
        /// The report comes from a platform bridge that a newer open replaced.
        case dropStaleGeneration
        /// The service is stopping (or a stop is newer than the in-flight start). Active stops are
        /// silent by contract.
        case dropStopping
        /// The live service already cancelled the tunnel with a reason.
        case dropAlreadyReported
    }

    /// The identifier of the current session. Zero means "no session has begun yet".
    public private(set) var session: UInt64 = 0

    /// The service instance that is currently allowed to report. Bumped by `beginSession` and by
    /// every `beginServiceRestart`.
    public private(set) var serviceGeneration: UInt64 = 0

    /// The PacketFlow bridge that is currently allowed to report. Bumped by `beginSession` and by
    /// every `beginPlatformBridge`.
    public private(set) var platformGeneration: UInt64 = 0

    /// Incremented by every `beginStop`. A start attempt captures it before it begins and refuses
    /// to re-arm if a stop has been requested since.
    public private(set) var stopToken: UInt64 = 0

    private var isStopping = true
    private var hasReported = false

    public init() {}

    /// Opens a new session, invalidating every report that names the previous one.
    public mutating func beginSession() -> UInt64 {
        session &+= 1
        serviceGeneration &+= 1
        platformGeneration &+= 1
        stopToken &+= 1
        isStopping = false
        hasReported = false
        return session
    }

    /// Marks the current service as stopping and returns the token a start attempt compares.
    ///
    /// A stop also retires every platform bridge that exists now: the bridge belongs to the TUN
    /// open the stop is closing, and a rebuild creates its replacement only after this. Whether or
    /// not a replacement appears, the retired bridge can no longer cancel anything.
    ///
    /// Idempotent; legal before any session (a stop that arrives before the first start leaves the
    /// gate closed, so a later report cannot cancel anything).
    @discardableResult
    public mutating func beginStop() -> UInt64 {
        isStopping = true
        platformGeneration &+= 1
        stopToken &+= 1
        return stopToken
    }

    /// Re-arms the rule for a service instance that is about to replace the stopped one.
    ///
    /// - Parameter expectedStopToken: the `stopToken` the caller read when its start attempt
    ///   began. If a stop has been requested since, the stop is newer than the attempt: the gate
    ///   stays closed and this returns nil. That is what keeps a start that was already in flight
    ///   from re-opening a gate a concurrent stop just closed.
    /// - Returns: the new service generation, or nil when the attempt was superseded by a stop.
    @discardableResult
    public mutating func beginServiceRestart(ifStopTokenIs expectedStopToken: UInt64) -> UInt64? {
        guard expectedStopToken == stopToken else {
            return nil
        }
        serviceGeneration &+= 1
        isStopping = false
        hasReported = false
        return serviceGeneration
    }

    /// Allocates the generation a platform PacketFlow bridge reports under.
    public mutating func beginPlatformBridge() -> UInt64 {
        platformGeneration &+= 1
        return platformGeneration
    }

    /// A report from the libbox reporter.
    ///
    /// Go has already dropped reports from replaced tunnel generations
    /// (`tunnelGeneration.claim`), so this path checks the session and the stop state; the
    /// generation filter for the platform's own bridge lives in `decidePlatformReport`.
    public mutating func decideCoreReport(session reportedSession: UInt64) -> Decision {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        return decideLiveReport()
    }

    /// A report from a platform PacketFlow bridge, which the Go layer cannot see.
    ///
    /// The stop check comes before the generation check on purpose: during an active stop the
    /// honest answer is "the tunnel is stopping", whatever generation the bridge belonged to.
    public mutating func decidePlatformReport(session reportedSession: UInt64,
                                              generation reportedGeneration: UInt64) -> Decision
    {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        if isStopping {
            return .dropStopping
        }
        guard reportedGeneration == platformGeneration else {
            return .dropStaleGeneration
        }
        return decideLiveReport()
    }

    private mutating func decideLiveReport() -> Decision {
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

    @discardableResult
    public func beginStop() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginStop()
    }

    public func currentStopToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.stopToken
    }

    public func beginServiceRestart(ifStopTokenIs expectedStopToken: UInt64) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginServiceRestart(ifStopTokenIs: expectedStopToken)
    }

    public func beginPlatformBridgeGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginPlatformBridge()
    }

    public func decideCoreReport(session: UInt64) -> TunnelFailureTakeover.Decision {
        lock.lock()
        defer { lock.unlock() }
        return takeover.decideCoreReport(session: session)
    }

    public func decidePlatformReport(session: UInt64,
                                     generation: UInt64) -> TunnelFailureTakeover.Decision
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.decidePlatformReport(session: session, generation: generation)
    }

    /// The session a resource created now belongs to.
    public func currentSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.session
    }
}
