import Foundation
#if canImport(Darwin)
    import Darwin
#endif

/// App-facing state for the iOS memory-fuse feature. Pure Foundation so host tests can exercise
/// permission, dedupe and recovery decisions without UserNotifications or NetworkExtension.
public enum MemoryFuseNotificationPermission: String, Codable, Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral
}

public struct MemoryFuseNotificationSettings: Equatable, Sendable {
    public var alertsEnabled: Bool
    public var soundsEnabled: Bool
    public var notificationCenterEnabled: Bool

    public init(alertsEnabled: Bool, soundsEnabled: Bool, notificationCenterEnabled: Bool) {
        self.alertsEnabled = alertsEnabled
        self.soundsEnabled = soundsEnabled
        self.notificationCenterEnabled = notificationCenterEnabled
    }
}

public struct MemoryFusePresentationOptions: Equatable, Sendable {
    public var banner: Bool
    public var list: Bool
    public var sound: Bool

    public static let none = MemoryFusePresentationOptions(banner: false, list: false, sound: false)
}

/// Authorization is requested only after an explicit user enable action that also accepted the
/// dedicated purpose/foreground notice. Existing status is never upgraded by this code.
public struct MemoryFuseNotificationPolicy: Equatable, Sendable {
    public private(set) var userEnabled: Bool
    public var purposeNoticeAccepted: Bool
    public private(set) var permission: MemoryFuseNotificationPermission
    public private(set) var settings: MemoryFuseNotificationSettings

    public init(userEnabled: Bool = false, purposeNoticeAccepted: Bool = false,
                permission: MemoryFuseNotificationPermission = .notDetermined,
                settings: MemoryFuseNotificationSettings = .init(alertsEnabled: true, soundsEnabled: true, notificationCenterEnabled: true))
    {
        self.userEnabled = userEnabled
        self.purposeNoticeAccepted = purposeNoticeAccepted
        self.permission = permission
        self.settings = settings
    }

    /// Returns true only when the caller must now present Apple's authorization prompt.
    public mutating func userSetEnabled(_ enabled: Bool) -> Bool {
        userEnabled = enabled
        return enabled && purposeNoticeAccepted && permission == .notDetermined
    }

    public mutating func applyPermission(_ newValue: MemoryFuseNotificationPermission) {
        permission = newValue
    }

    public mutating func applySettings(_ newValue: MemoryFuseNotificationSettings) {
        settings = newValue
    }

    public var canDeliverSystemNotice: Bool {
        guard userEnabled else { return false }
        switch permission {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined, .denied: return false
        }
    }

    /// Frozen foreground options from alert/sound/notification-center settings. In-app fault text
    /// is independent from this value and is shown even when denied or user notifications disabled.
    public var presentationOptions: MemoryFusePresentationOptions {
        guard canDeliverSystemNotice else { return .none }
        return MemoryFusePresentationOptions(
            banner: settings.alertsEnabled,
            list: settings.notificationCenterEnabled,
            sound: settings.soundsEnabled
        )
    }

    /// A user who enabled notifications but denied permission or disabled every presentation
    /// channel gets an explicit path to system settings.
    public var shouldOfferSystemSettings: Bool {
        guard userEnabled else { return false }
        if permission == .denied { return true }
        return permission != .notDetermined && !settings.alertsEnabled && !settings.soundsEnabled && !settings.notificationCenterEnabled
    }
}

public enum MemoryFuseReconcileTrigger: String, Sendable {
    case coldLaunch, foreground, statusChange
}

public struct MemoryFuseFaultNotice: Equatable, Sendable {
    public let eventID: String
    /// Durable protection session that produced this notice. A later confirmed connected session
    /// clears it; the same session's stale system error cannot recreate it after a normal stop.
    public let sessionID: String?
    public let title: String
    public let appMessage: String
    public let directTrafficWarning: String
    public let canReconnectManually: Bool
    public let isConfirmedFuseError: Bool
}

/// The one user-facing wording shared by the extension's immediate local notification and the
/// App's durable reconciliation, so the same fuse event cannot describe two different causes.
public enum MemoryFuseSystemNoticeText {
    public static let fuseTitle = "VPN stopped to protect memory"
    public static let unconfirmedTitle = "VPN did not finish shutting down"
    public static let directTrafficWarning =
        "The VPN is disconnected. Traffic may go directly to the internet until you reconnect."

    /// A session has at most one visible system notice. An unconfirmed-end warning may be
    /// upgraded in place to the confirmed fuse without creating a second notification identity.
    public static func notificationKey(sessionID: String) -> String {
        "memory-fuse-session:\(sessionID)"
    }

    public static func fuseBody(footprintBytes: UInt64?) -> String {
        let detail: String
        if let bytes = footprintBytes, bytes > 0 {
            detail = "JiejieBox stopped the VPN after physical memory use reached its safety limit (\(bytes / (1024 * 1024)) MiB). Automatic reconnect stays paused until you choose Reconnect manually."
        } else {
            detail = "JiejieBox stopped the VPN at its memory safety limit. Automatic reconnect stays paused until you choose Reconnect manually."
        }
        return detail + "\n\n" + directTrafficWarning
    }
}

/// App-internal fault presentation is always available. System-notification eligibility is applied
/// separately by the caller through MemoryFuseNotificationPolicy; denial never suppresses appMessage.
public struct MemoryFuseAppReconciler {
    public init() {}

    public func reconcile(trigger: MemoryFuseReconcileTrigger,
                          tunnelIsActive: Bool,
                          userStopped: Bool,
                          protection: MemoryFuseProtectionRecord?,
                          lastDisconnectErrorDomain: String?,
                          lastDisconnectErrorCode: Int?,
                          lastDisconnectErrorIsFresh: Bool,
                          connectionKnown: Bool = true) -> MemoryFuseFaultNotice?
    {
        guard !userStopped, !tunnelIsActive else { return nil }
        let recordMatchesErrorSession = protection?.manualRecoveryRequired == true
            || (protection?.fuseSessionID != nil && protection?.fuseSessionID == protection?.sessionID)
        // Apple exposes a last-disconnect error per connection, not per tunnel session. Only bind a
        // memory-fuse error to the durable session that actually recorded that terminal event.
        // A stale error from an older session cannot falsely label the new recovered session.
        let fixedError = lastDisconnectErrorIsFresh && recordMatchesErrorSession
            && lastDisconnectErrorDomain == MemoryFusePolicy.errorDomain
            && lastDisconnectErrorCode == MemoryFusePolicy.errorCode
        // Without the selected profile connection we cannot classify an unfused armed record as an
        // abnormal end: the tunnel may be connected normally. Confirmed fuse/manual-fuse evidence
        // remains presentable from the durable record alone.
        let unconfirmedEnd = connectionKnown && protection?.protectionActive == true
        guard fixedError || unconfirmedEnd || (protection?.manualRecoveryRequired == true)
        else { return nil }
        let confirmedFuse = fixedError || protection?.manualRecoveryRequired == true
        // Notification identity is stable for the whole session. Delayed persistence can
        // upgrade strength 1 (unconfirmed-end) to strength 2 (confirmed fuse) in place.
        let eventID = MemoryFuseSystemNoticeText.notificationKey(
            sessionID: protection?.sessionID ?? "no-session"
        )
        let title = confirmedFuse ? MemoryFuseSystemNoticeText.fuseTitle : MemoryFuseSystemNoticeText.unconfirmedTitle
        let body: String
        if confirmedFuse {
            body = MemoryFuseSystemNoticeText.fuseBody(footprintBytes: protection?.fuseFootprintBytes)
        } else {
            body = "The last VPN session ended without a confirmed normal stop. Automatic reconnect stays paused until you choose Reconnect manually.\n\n" + MemoryFuseSystemNoticeText.directTrafficWarning
        }
        return MemoryFuseFaultNotice(
            eventID: eventID,
            sessionID: protection?.sessionID,
            title: title,
            appMessage: body,
            directTrafficWarning: MemoryFuseSystemNoticeText.directTrafficWarning,
            canReconnectManually: true,
            isConfirmedFuseError: confirmedFuse
        )
    }
}

/// Persistent one-notice-per-event ledger. The event ID changes for each fuse/unconfirmed session;
/// repeated notifications, foreground/status reconciliation and cold launches cannot duplicate it.
public final class MemoryFuseNoticeLedger: @unchecked Sendable {
    private let url: URL
    private let lockURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(directory: URL = FilePath.sharedDirectory, fileManager: FileManager = .default) {
        url = directory.appendingPathComponent("memory_fuse_notice_ledger.json")
        lockURL = directory.appendingPathComponent("memory_fuse_notice_ledger.lock")
        self.fileManager = fileManager
    }

    /// Strength 1 is an unconfirmed-end warning; strength 2 is the confirmed memory fuse.
    /// A stronger reservation for the same session may upgrade the earlier notice in place.
    private struct State: Codable {
        var presentedEventIDs: [String]
        var strengths: [String: Int]?
    }

    private func readStateLocked() -> State {
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(State.self, from: data) {
            return decoded
        }
        return State(presentedEventIDs: [])
    }

    private func writeStateLocked(_ state: State) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        return (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    private func acquireCrossProcessLockLocked() -> Int32? {
        guard (try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
        else { return nil }
        #if canImport(Darwin)
            let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { return nil }
            while flock(fd, LOCK_EX) != 0 {
                if errno != EINTR {
                    _ = close(fd)
                    return nil
                }
            }
            return fd
        #else
            return 1
        #endif
    }

    private func releaseCrossProcessLock(_ fd: Int32) {
        #if canImport(Darwin)
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        #endif
    }

    /// Reserve one delivery (or an upgrade to a stronger cause) for this session-stable key.
    /// Returns the previous strength (0 means none), or nil when already at/past the requested
    /// strength or the shared ledger is unavailable. The caller must restore the previous
    /// strength with rollback if the platform rejects submission.
    public func reserve(_ eventID: String, strength: Int) -> Int? {
        let wanted = max(1, strength)
        lock.lock(); defer { lock.unlock() }
        guard let fd = acquireCrossProcessLockLocked() else { return nil }
        defer { releaseCrossProcessLock(fd) }
        var state = readStateLocked()
        var strengths = state.strengths ?? Dictionary(uniqueKeysWithValues: state.presentedEventIDs.map { ($0, 1) })
        let previous = strengths[eventID] ?? 0
        guard previous < wanted else { return nil }
        strengths[eventID] = wanted
        if !state.presentedEventIDs.contains(eventID) { state.presentedEventIDs.append(eventID) }
        // Keep a small recent set; sessions are unique and a later fuse can only upgrade them.
        while state.presentedEventIDs.count > 32 {
            let removed = state.presentedEventIDs.removeFirst()
            strengths.removeValue(forKey: removed)
        }
        state.strengths = strengths
        guard writeStateLocked(state) else { return nil }
        return previous
    }

    public func claim(_ eventID: String) -> Bool {
        reserve(eventID, strength: 1) != nil
    }

    /// Restore exactly the strength that existed before a failed submission. If the entry has
    /// since reached a different strength, leave it untouched so another owner's successful
    /// delivery/upgrade cannot be undone.
    @discardableResult
    public func rollback(_ eventID: String, strength: Int, previousStrength: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let fd = acquireCrossProcessLockLocked() else { return false }
        defer { releaseCrossProcessLock(fd) }
        var state = readStateLocked()
        var strengths = state.strengths ?? Dictionary(uniqueKeysWithValues: state.presentedEventIDs.map { ($0, 1) })
        guard strengths[eventID] == max(1, strength) else { return false }
        if previousStrength > 0 {
            strengths[eventID] = previousStrength
        } else {
            strengths.removeValue(forKey: eventID)
            state.presentedEventIDs.removeAll { $0 == eventID }
        }
        if !state.presentedEventIDs.contains(eventID), previousStrength > 0 {
            state.presentedEventIDs.append(eventID)
        }
        state.strengths = strengths
        return writeStateLocked(state)
    }

    /// Full rollback helper retained for callers without a strength reservation.
    @discardableResult
    public func release(_ eventID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let fd = acquireCrossProcessLockLocked() else { return false }
        defer { releaseCrossProcessLock(fd) }
        var state = readStateLocked()
        state.presentedEventIDs.removeAll { $0 == eventID }
        state.strengths?.removeValue(forKey: eventID)
        return writeStateLocked(state)
    }
}

/// Small App-Group opt-in record readable by the extension. Notification authorization itself
/// remains owned by Apple; this only records the user's explicit enable/purpose decision so the
/// extension may submit an immediate local notice while the containing App is suspended.
public struct MemoryFuseNotificationOptIn: Codable, Equatable, Sendable {
    public var userEnabled: Bool
    public var purposeAccepted: Bool

    public static let disabled = MemoryFuseNotificationOptIn(userEnabled: false, purposeAccepted: false)
    public var allowsExtensionNotice: Bool { userEnabled && purposeAccepted }
}

public final class MemoryFuseNotificationOptInStore: @unchecked Sendable {
    private let url: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(directory: URL = FilePath.sharedDirectory, fileManager: FileManager = .default) {
        url = directory.appendingPathComponent("memory_fuse_notification_opt_in.json")
        self.fileManager = fileManager
    }

    @discardableResult
    public func save(enabled: Bool, purposeAccepted: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = MemoryFuseNotificationOptIn(userEnabled: enabled, purposeAccepted: purposeAccepted)
        guard let data = try? JSONEncoder().encode(value),
              (try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
              (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        else { return false }
        return true
    }

    public func read() -> MemoryFuseNotificationOptIn {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(MemoryFuseNotificationOptIn.self, from: data)
        else { return .disabled }
        return value
    }
}

public enum MemoryFuseManualRecovery {
    /// Only this explicit App action creates the short-lived one-time token and returns options
    /// that the App passes to its explicit startVPNTunnel call. Widget/OnDemand paths never call it.
    public static func makeStartOptions(store: MemoryFuseProtectionStore) throws -> [String: NSObject] {
        let recovery = try store.prepareManualRecoveryToken()
        return [MemoryFusePolicy.recoveryOptionKey: NSString(string: recovery.token)]
    }
}

public enum MemoryFuseUserNotice {
    public static let abnormalExitAndManualRecovery =
        "If JiejieBox cannot confirm that a VPN session ended normally — including after a memory fuse, crash, forced termination, or other abnormal exit — it pauses automatic reconnect. This can also apply to abnormal exits unrelated to memory. Reconnect manually in JiejieBox with a fresh one-time recovery action; On Demand, widgets and settings shortcuts cannot clear this protection."
    public static let temporaryDirectTraffic =
        "While protection is active the VPN is disconnected, so network traffic may go directly to the internet. JiejieBox does not claim to block traffic in this state."
    public static let notificationPurpose =
        "Enable notifications only if you want JiejieBox to tell you when the VPN stops for a memory-fuse or unconfirmed-end safety recovery, including while the app is not open. Notifications are optional; the in-app fault message and manual Reconnect action remain available if you deny permission."
}

/// Pure orchestration used by the App adapter. It has no singleton and performs no I/O beyond the
/// injected notification callback/ledger, making all dedupe and permission decisions host-testable.
public final class MemoryFuseAppCoordinator {
    private let store: MemoryFuseProtectionStore
    private let ledger: MemoryFuseNoticeLedger
    private let reconciler = MemoryFuseAppReconciler()
    private let lock = NSLock()
    private var notificationPolicy = MemoryFuseNotificationPolicy()
    private var currentNotice: MemoryFuseFaultNotice?

    public init(store: MemoryFuseProtectionStore, ledger: MemoryFuseNoticeLedger) {
        self.store = store
        self.ledger = ledger
    }

    public var notice: MemoryFuseFaultNotice? { lock.lock(); defer { lock.unlock() }; return currentNotice }
    public var notifications: MemoryFuseNotificationPolicy { lock.lock(); defer { lock.unlock() }; return notificationPolicy }

    public func updateNotificationPurposeAccepted(_ accepted: Bool) {
        lock.lock(); defer { lock.unlock() }; notificationPolicy.purposeNoticeAccepted = accepted
    }

    /// Call from the explicit user Enable toggle. Returns true iff the system permission prompt
    /// should be requested now.
    public func userSetNotificationsEnabled(_ enabled: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return notificationPolicy.userSetEnabled(enabled)
    }

    public func updateNotificationAuthorization(_ permission: MemoryFuseNotificationPermission) {
        lock.lock(); defer { lock.unlock() }; notificationPolicy.applyPermission(permission)
    }

    public func updateNotificationSettings(_ settings: MemoryFuseNotificationSettings) {
        lock.lock(); defer { lock.unlock() }; notificationPolicy.applySettings(settings)
    }

    /// Reconciliation entry for cold launch, foreground activation and VPN status changes.
    /// `notice` is reconstructed from durable protection on every call, so a cold launch still
    /// shows manual recovery even when the system-notification ledger already claimed the event.
    /// The return value is the candidate for optional system delivery. The adapter must refresh
    /// authorization and atomically claim it AFTER eligibility succeeds; denial never suppresses
    /// the durable in-App `notice`.
    public func reconcile(trigger: MemoryFuseReconcileTrigger, tunnelIsActive: Bool, userStopped: Bool,
                          tunnelIsConnected: Bool = false,
                          lastDisconnectErrorDomain: String? = nil, lastDisconnectErrorCode: Int? = nil,
                          lastDisconnectErrorIsFresh: Bool = false, connectionKnown: Bool = true) -> MemoryFuseFaultNotice?
    {
        let record: MemoryFuseProtectionRecord?
        do {
            record = try store.read()
        } catch {
            // Unreadable protection is never evidence that recovery completed. Preserve any current
            // in-App notice and emit no new system notification.
            return nil
        }
        if tunnelIsConnected, let record, record.protectionActive, !record.manualRecoveryRequired {
            lock.lock()
            if let current = currentNotice, current.sessionID != record.sessionID {
                // Only a recovered/new armed session that is actually connected clears the old
                // manual-recovery banner. Accepting startVPNTunnel or reaching connecting is not enough.
                currentNotice = nil
            }
            lock.unlock()
        }
        guard let notice = reconciler.reconcile(
            trigger: trigger, tunnelIsActive: tunnelIsActive, userStopped: userStopped,
            protection: record, lastDisconnectErrorDomain: lastDisconnectErrorDomain,
            lastDisconnectErrorCode: lastDisconnectErrorCode, lastDisconnectErrorIsFresh: lastDisconnectErrorIsFresh,
            connectionKnown: connectionKnown
        ) else { return nil }
        lock.lock(); currentNotice = notice; lock.unlock()
        return notice
    }

    /// Reserve the optional system delivery only after the adapter verified actual eligibility.
    /// Returns the previous strength for rollback, or nil when already delivered/upgraded.
    public func reserveSystemNotice(_ notice: MemoryFuseFaultNotice) -> Int? {
        ledger.reserve(notice.eventID, strength: notice.isConfirmedFuseError ? 2 : 1)
    }

    /// Roll back a reservation when the platform rejects submission, so later reconciliation can
    /// retry without turning dedupe into permanent notice loss.
    @discardableResult
    public func rollbackSystemNotice(_ notice: MemoryFuseFaultNotice, strength: Int, previousStrength: Int) -> Bool {
        ledger.rollback(notice.eventID, strength: strength,
                        previousStrength: previousStrength)
    }

    /// Only the explicit in-App recovery button calls this. It prepares the token and invokes the
    /// caller's explicit tunnel start. The in-App banner stays until reconciliation confirms that
    /// the newly armed session is actually connected; merely accepting the start is not enough.
    public func reconnectManually(start: (_ options: [String: NSObject]) throws -> Void) throws {
        let options = try MemoryFuseManualRecovery.makeStartOptions(store: store)
        try start(options)
    }
}
