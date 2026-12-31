import Foundation

/// Lifecycle, recovery, and cadence decisions for a command subscription.
///
/// This is the decision `CommandClient` makes around its connection, extracted so that it can be
/// driven directly. The client still owns the transport through `activeConnectionToken`; this
/// value only decides whether a subscription is wanted, whether it is parked, whether a live
/// traffic view asks for the fast cadence, and whether an unexpected loss may be rebuilt.
///
/// # Why the loss has to drive the rebuild
///
/// `scenePhase` becoming active calls `ExtensionEnvironments.connect()`, and that only connects
/// while `!isConnected`. But the scene becomes active *before* the death of the old stream has been
/// observed, so at that moment `isConnected` is still true and the foreground call returns having
/// done nothing. The observation arrives afterwards, and nothing was watching for it - so the
/// subscription stayed dead, and every card reading `status` stopped updating until the app was
/// relaunched. The rebuild therefore has to be driven from the loss itself.
///
/// # Why it is bounded
///
/// A tunnel that is genuinely gone must not produce a retry loop, so recovery is attempted at most
/// once per loss. The bound is re-armed only by a connection that actually succeeded, which makes
/// it "one attempt per loss" rather than "one attempt per process": a subscription that comes up
/// and later dies again is recoverable in its turn.
///
/// Foundation only, and free of Libbox, so the file that decides is the file the tests compile.
public enum CommandSubscriptionCadence: Equatable, Sendable {
    case liveTraffic
    case ordinary
    case inactive

    public static let liveTrafficIntervalNanoseconds: Int64 = 1_000_000_000
    public static let ordinaryIntervalNanoseconds: Int64 = 3_000_000_000

    public var intervalNanoseconds: Int64? {
        switch self {
        case .liveTraffic:
            return Self.liveTrafficIntervalNanoseconds
        case .ordinary:
            return Self.ordinaryIntervalNanoseconds
        case .inactive:
            return nil
        }
    }
}

/// A view-owned demand token. Holding one keeps the live-traffic cadence selected; releasing it
/// lets the ordinary cadence return once the last holder leaves. The id is opaque to callers.
public struct CommandLiveTrafficLease: Hashable, Sendable {
    fileprivate let id: UInt64
}

public struct CommandSubscriptionRecovery: Equatable, Sendable {
    /// Whether a subscription is wanted at all. Raised when a connection is asked for, lowered by a
    /// teardown the client asked for. This is what tells an unexpected loss apart from a
    /// `disconnect()` the client meant, so a teardown cannot start a reconnect.
    public private(set) var wantsConnection = false

    /// Whether the client has parked the connection for a trip through the background. While this
    /// is set, a teardown is expected and nothing should be rebuilt until `resume()`.
    public private(set) var isSuspended = false

    /// Whether an unexpected loss has already been recovered from. Cleared by a connection that
    /// succeeded, and by a teardown.
    public private(set) var hasAttemptedRecovery = false

    /// Leases belong to visible views, not to the transport. They survive a background park and an
    /// explicit teardown, and are released only by their owner disappearing.
    private var liveTrafficLeaseIDs: Set<UInt64> = []
    private var nextLiveTrafficLeaseID: UInt64 = 0

    public init() {}

    /// Whether any visible traffic view currently asks for the live cadence.
    public var hasLiveTrafficDemand: Bool {
        !liveTrafficLeaseIDs.isEmpty
    }

    /// The single cadence decision used by `CommandClient` when it builds its options.
    public var cadence: CommandSubscriptionCadence {
        guard wantsConnection, !isSuspended else {
            return .inactive
        }
        return hasLiveTrafficDemand ? .liveTraffic : .ordinary
    }

    public var statusIntervalNanoseconds: Int64? {
        cadence.intervalNanoseconds
    }

    /// Records that a view needs the live cadence. The returned token must be released when that
    /// view disappears; keeping it in a Set makes duplicate releases harmless.
    public mutating func acquireLiveTrafficLease() -> CommandLiveTrafficLease {
        var id = nextLiveTrafficLeaseID &+ 1
        while liveTrafficLeaseIDs.contains(id) {
            id = id &+ 1
        }
        nextLiveTrafficLeaseID = id
        liveTrafficLeaseIDs.insert(id)
        return CommandLiveTrafficLease(id: id)
    }

    /// - Returns: whether this call removed a live lease. Releasing an already released token is a
    ///   no-op, so a view that disappears twice cannot release another view's lease.
    @discardableResult
    public mutating func releaseLiveTrafficLease(_ lease: CommandLiveTrafficLease) -> Bool {
        liveTrafficLeaseIDs.remove(lease.id) != nil
    }

    /// A connection was asked for. This may be recorded while parked: it preserves the demand for
    /// `resume()` without itself starting a transport attempt.
    public mutating func connectionRequested() {
        wantsConnection = true
    }

    /// A connection came up. This is what re-arms the recovery bound.
    public mutating func connectionEstablished() {
        hasAttemptedRecovery = false
    }

    /// The client is tearing the connection down on purpose, so there is no loss to recover from.
    /// Live traffic leases are deliberately preserved: they describe what is on screen, and with
    /// no wanted connection they cannot resurrect it on `resume()`.
    public mutating func teardownRequested() {
        wantsConnection = false
        hasAttemptedRecovery = false
        isSuspended = false
    }

    /// The connection is being parked for the background. It applies to local and remote command
    /// streams alike; wanted and live-traffic demand are retained for the return to foreground.
    public mutating func suspend() {
        isSuspended = true
    }

    /// The connection is being brought back after `suspend()`.
    public mutating func resume() {
        isSuspended = false
    }

    /// Whether a transport attempt would be allowed to start right now.
    ///
    /// Already connected, already connecting, and parked for the background all refuse an attempt.
    /// `connect()` may still record intent while parked and wait for `resume()`.
    public func acceptsConnect(isConnected: Bool, isConnecting: Bool) -> Bool {
        !isConnected && !isConnecting && !isSuspended
    }

    /// Whether a connection that ended should be rebuilt, and records the attempt when it should.
    ///
    /// - Parameter wasLive: whether a subscription had actually been established. An attempt that
    ///   never came up is not a loss the user sees as "the cards stopped"; it reports through
    ///   `lastError` instead, and must not spin.
    /// - Returns: `true` exactly once per loss, while a subscription is still wanted and the
    ///   connection is not parked.
    public mutating func recoverIfNeeded(wasLive: Bool) -> Bool {
        guard wasLive, wantsConnection, !isSuspended, !hasAttemptedRecovery else {
            return false
        }
        hasAttemptedRecovery = true
        return true
    }
}
