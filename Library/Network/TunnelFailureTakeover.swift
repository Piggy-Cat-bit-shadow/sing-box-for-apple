import Foundation

/// Decides whether a tunnel-failure report may end the current service instance (HK-P1-03).
///
/// # What reports, and why the platform still needs a rule
///
/// The core reports the first unexpected exit of a TUN stack through
/// `TunFailureGenerationReporter.reportTunFailure`. The Go side already guarantees
/// that a report belongs to the currently published tunnel generation and that one generation
/// produces at most one report (`tunnelGeneration.claim`). What the Go side cannot see is the
/// platform's own lifecycle:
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
///   * the Go claim releases the generation lock before it calls the reporter, so a callback
///     claimed for the old TUN can be delivered after the rebuild reopened a new one. That old
///     callback must not consume the new service's one report (HK-P1-03-R3). The generation the
///     claim accepted travels with the callback, and this rule compares it with the generation the
///     platform adopted for the TUN that is running now;
///   * a platform PacketFlow bridge is created per TUN open. A bridge left over from an earlier
///     open must not cancel the one that replaced it.
///
/// # The identities
///
///   * `session` - allocated by `beginSession()` for one NetworkExtension session. A report that
///     names an older session is stale.
///   * `serviceGeneration` - bumped by `beginServiceRestart` after an apply that actually
///     reinstalled the TUN. That is also what resets "already reported": a live reload
///     (`unchanged`/`applied_live`) keeps the same TUN and must not hand out a second report.
///   * `coreGeneration` - the libbox tunnel generation the current service runs. The provider
///     adopts it from `CommandServer.currentTunnelGeneration` right after the reinstall, and a
///     core report carrying any other number is dropped before it can consume the entitlement.
///   * `platformGeneration` - allocated for each PacketFlow bridge and retired by every stop. The
///     Go layer filters stale tunnel generations itself, but a platform bridge is invisible to it,
///     so its own generation is checked here.
///
/// A stop does not bump the service generation: it sets `isStopping`, retires the platform
/// generations, and returns the token a start attempt compares. If a stop arrived after the
/// attempt captured its token, `beginServiceRestart` refuses to re-open the gate - the stop wins,
/// and every report stays silent.
///
/// # Applying is a window, not an instant
///
/// The core publishes a replacement generation inside the apply, but the platform learns its
/// number only when the apply returns. A report that arrives in between would be judged against
/// the generation the rebuild is replacing, so it would cancel the tunnel that is replacing it -
/// the exact failure this rule exists to prevent, moved from "after adoption" to "before
/// adoption". `beginApply()`/`endApply()` bracket that window and hold core reports until the
/// adopted number is known; `drainDeferredCoreReports()` then applies them, where the replaced
/// generation is stale by construction. The platform bridge has the same window - its replacement
/// is created inside the apply - so its reports are held the same way and drained against the
/// bridge generation that is current afterwards.
public struct TunnelFailureTakeover {
    public enum Decision: Equatable {
        /// The first report of the live service: the tunnel may be cancelled with this reason.
        case cancel
        /// The report names a session that is no longer current. Nothing may happen.
        case dropStaleSession
        /// The report belongs to a tunnel that a rebuild replaced (core or platform generation).
        case dropStaleGeneration
        /// The service is stopping (or a stop is newer than the in-flight start). Active stops are
        /// silent by contract.
        case dropStopping
        /// The live service already cancelled the tunnel with a reason.
        case dropAlreadyReported
        /// The report arrived while an apply was in flight. The verdict waits for the apply to
        /// adopt (or keep) a generation, because only then is the report's generation known to be
        /// stale or current. The provider evaluates it again through `drainDeferredCoreReports()`.
        case deferred
    }

    /// The identifier of the current session. Zero means "no session has begun yet".
    public private(set) var session: UInt64 = 0

    /// The service instance that is currently allowed to report. Bumped by `beginSession` and by
    /// every `beginServiceRestart`.
    public private(set) var serviceGeneration: UInt64 = 0

    /// The libbox tunnel generation the current service runs, when the provider has adopted one.
    public private(set) var coreGeneration: Int64?

    /// The PacketFlow bridge that is currently allowed to report. Bumped by `beginSession` and by
    /// every `beginPlatformBridge`, and retired by every `beginStop`.
    public private(set) var platformGeneration: UInt64 = 0

    /// Incremented by every `beginStop`. A start attempt captures it before it begins and refuses
    /// to re-arm if a stop has been requested since.
    public private(set) var stopToken: UInt64 = 0

    private var isStopping = true
    private var hasReported = false

    /// The number of applies currently in flight.
    ///
    /// The publish inside the core is not visible here: the provider learns the new generation only
    /// after the apply call returns. A report that arrives in between must not be judged against
    /// the generation the platform has adopted so far, because that one is about to be replaced.
    /// Reports that arrive while this is positive are held and judged once the **last** attempt
    /// closes its window.
    ///
    /// A counter, not a boolean, because two attempts can overlap: `startService` runs its apply
    /// under the service lifecycle lock but adopts and closes outside it, so a second attempt can
    /// begin before the first closes. A boolean let the earlier attempt's close end the window the
    /// later attempt was still using, and the later attempt's pre-adoption report was then judged
    /// against the generation it was replacing.
    private var applyDepth = 0

    private var isApplying: Bool {
        applyDepth > 0
    }

    /// The reports held while `isApplying` is true. At most one per generation: `claim` already
    /// guarantees one report per generation, and a repeated entry would only repeat the verdict.
    private var deferredCoreReports: [(session: UInt64, generation: Int64, source: String, reason: String)] = []

    /// The platform bridge reports held while `isApplying` is true, for the same reason as the
    /// core reports: a rebuild creates the replacement bridge inside the apply, so a report of the
    /// bridge that is being replaced must not be judged against it.
    private var deferredPlatformReports: [(session: UInt64, generation: UInt64, source: String, reason: String)] = []

    public init() {}

    /// Opens a new session, invalidating every report that names the previous one.
    public mutating func beginSession() -> UInt64 {
        session &+= 1
        serviceGeneration &+= 1
        coreGeneration = nil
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

    /// A session-scoped stop for a callback that belongs to an earlier start. The newer session's
    /// failure gate is untouched when the expected session is no longer current.
    @discardableResult
    public mutating func beginStop(ifSessionIs expected: UInt64) -> UInt64? {
        guard expected == session else { return nil }
        return beginStop()
    }

    /// Re-arms the rule for a service instance that has just replaced the stopped one.
    ///
    /// The provider calls this **after** the apply result says the TUN was actually reinstalled,
    /// and passes the libbox generation that apply published. A live reload never reaches here, so
    /// the same TUN keeps its one report.
    ///
    /// - Parameter expectedStopToken: the `stopToken` the caller read when its start attempt
    ///   began. If a stop has been requested since, the stop is newer than the attempt: the gate
    ///   stays closed and this returns nil. That is what keeps a start that was already in flight
    ///   from re-opening a gate a concurrent stop just closed.
    /// - Returns: the new service generation, or nil when the attempt was superseded by a stop.
    @discardableResult
    public mutating func beginServiceRestart(ifStopTokenIs expectedStopToken: UInt64,
                                             coreGeneration: Int64) -> UInt64?
    {
        guard expectedStopToken == stopToken else {
            return nil
        }
        serviceGeneration &+= 1
        self.coreGeneration = coreGeneration
        isStopping = false
        hasReported = false
        return serviceGeneration
    }

    /// Allocates the generation a platform PacketFlow bridge reports under.
    public mutating func beginPlatformBridge() -> UInt64 {
        platformGeneration &+= 1
        return platformGeneration
    }

    /// Opens the deferral window for one apply.
    ///
    /// The provider calls this before it asks the core to apply a document and closes it with
    /// `endApply()` after the generation that apply published has been adopted. The window is
    /// what makes the publish inside the core and the platform's adoption of its number one
    /// ordered decision: a report that lands between them cannot be judged against the generation
    /// the rebuild is replacing.
    public mutating func beginApply() {
        applyDepth += 1
    }

    /// Closes this attempt's window; the provider calls it after adopting the apply's generation or
    /// after an attempt that ended without publishing one.
    ///
    /// This is the state-machine half of `finishApply()`. Production uses `finishApply()`, which
    /// closes and judges under one lock; this entry point exists for tests that drive the steps
    /// separately.
    ///
    /// - Returns: true when this was the last attempt in flight, so the held reports can be judged.
    ///   An earlier attempt closing its own window must not end the window a later attempt owns.
    @discardableResult
    mutating func endApply() -> Bool {
        applyDepth = max(0, applyDepth - 1)
        return applyDepth == 0
    }

    /// Closes this attempt's window and, when it is the last, judges the held reports.
    ///
    /// The close and the judgement happen in one call so a new attempt cannot begin between them:
    /// if it did, it would open a window, the earlier close would then return true, and the reports
    /// the new attempt holds would be judged against a generation that attempt has not adopted yet.
    /// The gate wraps this call in one lock acquisition for the same reason.
    ///
    /// The single lock is a structural property, not something a host test can prove: the suite
    /// runs single-threaded, so `testFinishApplyKeepsTheWindowOpenWhileAnotherAttemptIsInFlight`
    /// pins the depth guard, not concurrent timing.
    public mutating func finishApply()
        -> (core: [(decision: Decision, source: String, reason: String)],
            platform: [(decision: Decision, source: String, reason: String)])?
    {
        guard endApply() else {
            return nil
        }
        return (drainDeferredCoreReports(), drainDeferredPlatformReports())
    }

    /// Re-opens the stop latch for a service that this provider is replacing on purpose.
    ///
    /// The platform-settings rebuild stops the old service before it starts the new one, and that
    /// stop sets `isStopping`. Without this, the replacement's own first report - core or bridge -
    /// would be dropped as if the user had asked to stop, and the fail-closed path that reports a
    /// tunnel that came up broken would be silent.
    ///
    /// - Parameter expectedStopToken: the token the rebuild's own stop ended on. A genuine stop
    ///   that arrived later bumped the token, in which case this refuses and the latch stays
    ///   closed: the user's stop wins over the held report.
    @discardableResult
    public mutating func beginReplacement(ifStopTokenIs expectedStopToken: UInt64) -> Bool {
        guard expectedStopToken == stopToken else {
            return false
        }
        isStopping = false
        return true
    }

    /// A report from the libbox reporter, carrying the generation its claim accepted.
    ///
    /// A number that is not the current one belongs to a TUN that a rebuild replaced. It is
    /// dropped before the duplicate check, so it cannot consume the replacement's one report.
    /// When the provider has not adopted a generation yet (the first apply of a session), the
    /// first report's generation becomes the current one: there is no earlier TUN in that session
    /// that it could be confused with.
    ///
    /// While an apply is in flight the report is held instead of judged: the generation the apply
    /// publishes is not visible to the platform until the apply returns, so a verdict now would
    /// compare the report with a number that is already on its way out. The held report is decided
    /// by `drainDeferredCoreReports()` after adoption, where an old generation is stale by
    /// construction.
    public mutating func decideCoreReport(session reportedSession: UInt64,
                                          generation reportedGeneration: Int64,
                                          source: String = "",
                                          reason: String = "") -> Decision
    {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        if isStopping {
            return .dropStopping
        }
        if isApplying {
            if !deferredCoreReports.contains(where: { $0.generation == reportedGeneration }) {
                deferredCoreReports.append((reportedSession, reportedGeneration, source, reason))
            }
            return .deferred
        }
        return decideLiveCoreReport(session: reportedSession, generation: reportedGeneration)
    }

    /// Decides the reports held during the apply, against the generation the apply left running.
    ///
    /// Called once, after `endApply()`. A report whose generation the apply replaced is dropped
    /// here - that is the ordering this exists for - while a report of the generation that is
    /// still current keeps its normal verdict (cancel, duplicate, or stale session). A stop that
    /// began during the apply still wins over both.
    mutating func drainDeferredCoreReports()
        -> [(decision: Decision, source: String, reason: String)]
    {
        let held = deferredCoreReports
        deferredCoreReports.removeAll()
        return held.map {
            (decideLiveCoreReport(session: $0.session, generation: $0.generation), $0.source, $0.reason)
        }
    }

    private mutating func decideLiveCoreReport(session reportedSession: UInt64,
                                               generation reportedGeneration: Int64) -> Decision
    {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        if isStopping {
            return .dropStopping
        }
        if let coreGeneration, coreGeneration != reportedGeneration {
            return .dropStaleGeneration
        }
        if hasReported {
            return .dropAlreadyReported
        }
        if coreGeneration == nil {
            coreGeneration = reportedGeneration
        }
        hasReported = true
        return .cancel
    }

    /// A report from a platform PacketFlow bridge, which the Go layer cannot see.
    ///
    /// The stop check comes before the generation check on purpose: during an active stop the
    /// honest answer is "the tunnel is stopping", whatever generation the bridge belonged to.
    /// As with the core reports, a report that arrives while an apply is in flight is held: the
    /// rebuild creates its replacement bridge inside that apply, and judging the old bridge now
    /// would cancel the tunnel that is replacing it.
    public mutating func decidePlatformReport(session reportedSession: UInt64,
                                              generation reportedGeneration: UInt64,
                                              source: String = "",
                                              reason: String = "") -> Decision
    {
        guard reportedSession == session else {
            return .dropStaleSession
        }
        if isStopping {
            return .dropStopping
        }
        if isApplying {
            if !deferredPlatformReports.contains(where: { $0.generation == reportedGeneration }) {
                deferredPlatformReports.append((reportedSession, reportedGeneration, source, reason))
            }
            return .deferred
        }
        return decideLivePlatformReport(session: reportedSession, generation: reportedGeneration)
    }

    /// Decides the platform reports held during the apply, against the bridge generation that is
    /// current after it. A rebuild replaced the bridge, so its report is stale; a live apply kept
    /// it, so its report still counts.
    mutating func drainDeferredPlatformReports()
        -> [(decision: Decision, source: String, reason: String)]
    {
        let held = deferredPlatformReports
        deferredPlatformReports.removeAll()
        return held.map {
            (decideLivePlatformReport(session: $0.session, generation: $0.generation),
             $0.source, $0.reason)
        }
    }

    private mutating func decideLivePlatformReport(session reportedSession: UInt64,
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

    @discardableResult
    public func beginStop(ifSessionIs expected: UInt64) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginStop(ifSessionIs: expected)
    }

    public func currentStopToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.stopToken
    }

    public func beginServiceRestart(ifStopTokenIs expectedStopToken: UInt64,
                                    coreGeneration: Int64) -> UInt64?
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginServiceRestart(ifStopTokenIs: expectedStopToken, coreGeneration: coreGeneration)
    }

    public func beginPlatformBridgeGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginPlatformBridge()
    }

    /// Opens the deferral window for one apply; see `TunnelFailureTakeover.beginApply()`.
    public func beginApply() {
        lock.lock()
        defer { lock.unlock() }
        takeover.beginApply()
    }

    /// Closes this attempt's window; see `TunnelFailureTakeover.endApply()`. Tests use this to
    /// drive the close and the judgement separately; production uses `finishApply()`.
    ///
    /// - Returns: true when the last attempt in flight closed, i.e. when the held reports may be
    ///   judged against the adopted generation.
    @discardableResult
    func endApply() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return takeover.endApply()
    }

    /// Closes this attempt's window and, when it is the last, judges the held reports - under one
    /// lock, so no new attempt can open a window between the close and the judgement.
    public func finishApply()
        -> (core: [(decision: TunnelFailureTakeover.Decision, source: String, reason: String)],
            platform: [(decision: TunnelFailureTakeover.Decision, source: String, reason: String)])?
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.finishApply()
    }

    /// Re-opens the stop latch for a replacement this provider performs on purpose; see
    /// `TunnelFailureTakeover.beginReplacement(ifStopTokenIs:)`.
    ///
    /// - Returns: false when a stop newer than the rebuild's own stop arrived, in which case the
    ///   latch stays closed and the user's stop wins.
    @discardableResult
    public func beginReplacement(ifStopTokenIs expectedStopToken: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return takeover.beginReplacement(ifStopTokenIs: expectedStopToken)
    }

    /// Decides the reports held during the apply. Call once, after `endApply()`.
    func drainDeferredCoreReports()
        -> [(decision: TunnelFailureTakeover.Decision, source: String, reason: String)]
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.drainDeferredCoreReports()
    }

    public func decideCoreReport(session: UInt64,
                                 generation: Int64,
                                 source: String = "",
                                 reason: String = "") -> TunnelFailureTakeover.Decision
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.decideCoreReport(session: session,
                                         generation: generation,
                                         source: source,
                                         reason: reason)
    }

    public func decidePlatformReport(session: UInt64,
                                     generation: UInt64,
                                     source: String = "",
                                     reason: String = "") -> TunnelFailureTakeover.Decision
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.decidePlatformReport(session: session,
                                             generation: generation,
                                             source: source,
                                             reason: reason)
    }

    /// Decides the platform reports held during the apply. Call once, after `endApply()`.
    func drainDeferredPlatformReports()
        -> [(decision: TunnelFailureTakeover.Decision, source: String, reason: String)]
    {
        lock.lock()
        defer { lock.unlock() }
        return takeover.drainDeferredPlatformReports()
    }

    /// The libbox generation the current service runs, when the provider has adopted one.
    ///
    /// `nil` means "not adopted yet": the first core report of the session is allowed to adopt its
    /// number. After the initial start this is always non-nil.
    public func currentCoreGeneration() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return takeover.coreGeneration
    }

    /// The session a resource created now belongs to.
    public func currentSession() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return takeover.session
    }
}
