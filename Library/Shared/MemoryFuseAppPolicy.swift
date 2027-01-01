import Foundation
import Dispatch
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
    private let directory: URL
    private let url: URL
    private let lockURL: URL
    private let submissionURL: URL
    private let fileManager: FileManager
    /// Cross-thread lease gate: wait in beginReservation, signal from the platform add
    /// completion on possibly another thread. DispatchSemaphore is explicitly thread-agnostic,
    /// unlike NSLock which must be unlocked by its acquiring thread.
    private let submissionGate = DispatchSemaphore(value: 1)

    public init(directory: URL = FilePath.sharedDirectory, fileManager: FileManager = .default) {
        self.directory = directory
        url = directory.appendingPathComponent("memory_fuse_notice_ledger.json")
        lockURL = directory.appendingPathComponent("memory_fuse_notice_ledger.lock")
        submissionURL = directory.appendingPathComponent("memory_fuse_notice_submission.lock")
        self.fileManager = fileManager
    }

    /// Strength 1 is an unconfirmed-end warning; strength 2 is the confirmed memory fuse.
    /// Strengths are COMMITTED platform submissions. Pending fields identify the one in-flight
    /// submission while the cross-process submission lock is held; they are never treated as
    /// delivered strength and cannot suppress a retry after rollback or a crashed submitter.
    private struct State: Codable {
        var presentedEventIDs: [String]
        var strengths: [String: Int]?
        var pendingToken: String?
        var pendingEventID: String?
        var pendingStrength: Int?
    }

    private func readStateLocked() -> State {
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(State.self, from: data) {
            return decoded
        }
        return State(presentedEventIDs: [])
    }

    private func deliveredStrengths(_ state: State) -> [String: Int] {
        state.strengths ?? Dictionary(uniqueKeysWithValues: state.presentedEventIDs.map { ($0, 1) })
    }

    private func writeStateLocked(_ state: State) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        return (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    private func openLock(_ target: URL) -> Int32? {
        guard (try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return nil }
        #if canImport(Darwin)
            let fd = open(target.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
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

    private func closeLock(_ fd: Int32) {
        #if canImport(Darwin)
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
        #endif
    }

    /// Begin the sole authorized submission for a session-stable notification key. The
    /// cross-process submission mutex is held through the platform `add` completion, so a
    /// strength-1 warning can never complete after (and overwrite) a strength-2 fuse upgrade.
    /// Returns nil when this exact/stronger notice is already committed. The caller must finish
    /// the returned reservation with commit (platform accepted) or rollback (submission failed).
    public func beginReservation(_ eventID: String, strength: Int) -> MemoryFuseNoticeReservation? {
        let wanted = max(1, strength)
        submissionGate.wait()
        guard let submissionFD = openLock(submissionURL) else { submissionGate.signal(); return nil }
        guard let stateFD = openLock(lockURL) else {
            closeLock(submissionFD); submissionGate.signal(); return nil
        }
        var state = readStateLocked()
        let delivered = deliveredStrengths(state)
        let previous = delivered[eventID] ?? 0
        if previous >= wanted {
            closeLock(stateFD); closeLock(submissionFD); submissionGate.signal(); return nil
        }
        let token = UUID().uuidString
        state.strengths = delivered
        state.pendingToken = token
        state.pendingEventID = eventID
        state.pendingStrength = wanted
        let wrote = writeStateLocked(state)
        closeLock(stateFD)
        guard wrote else { closeLock(submissionFD); submissionGate.signal(); return nil }
        return MemoryFuseNoticeReservation(
            ledger: self, eventID: eventID, strength: wanted, token: token,
            submissionFD: submissionFD, previousStrength: previous
        )
    }

    fileprivate func finish(_ reservation: MemoryFuseNoticeReservation, committed: Bool) -> Bool {
        // The successful reservation owns submissionGate from beginReservation until this
        // method signals it. Signaling from the add completion's thread is intentional.
        guard let stateFD = openLock(lockURL) else {
            closeLock(reservation.submissionFD); submissionGate.signal(); return false
        }
        var state = readStateLocked()
        guard state.pendingToken == reservation.token,
              state.pendingEventID == reservation.eventID,
              state.pendingStrength == reservation.strength
        else {
            closeLock(stateFD); closeLock(reservation.submissionFD); submissionGate.signal(); return false
        }
        var delivered = deliveredStrengths(state)
        if committed, reservation.strength > (delivered[reservation.eventID] ?? 0) {
            delivered[reservation.eventID] = reservation.strength
            if !state.presentedEventIDs.contains(reservation.eventID) {
                state.presentedEventIDs.append(reservation.eventID)
            }
            while state.presentedEventIDs.count > 32 {
                let removed = state.presentedEventIDs.removeFirst()
                delivered.removeValue(forKey: removed)
            }
        }
        state.strengths = delivered
        state.pendingToken = nil
        state.pendingEventID = nil
        state.pendingStrength = nil
        let wrote = writeStateLocked(state)
        closeLock(stateFD)
        closeLock(reservation.submissionFD)
        submissionGate.signal()
        return wrote
    }
}

/// A single in-flight system-notification submission. While alive it owns the cross-process
/// submission order and the ledger's local lock. `commit` records the accepted strength;
/// `rollback` discards only the pending reservation and leaves prior committed deliveries.
public final class MemoryFuseNoticeReservation: @unchecked Sendable {
    fileprivate let ledger: MemoryFuseNoticeLedger
    public let eventID: String
    public let strength: Int
    public let previousStrength: Int
    fileprivate let token: String
    fileprivate let submissionFD: Int32
    private let activityLock = NSLock()
    private var active = true

    fileprivate init(ledger: MemoryFuseNoticeLedger, eventID: String, strength: Int,
                     token: String, submissionFD: Int32, previousStrength: Int)
    {
        self.ledger = ledger
        self.eventID = eventID
        self.strength = strength
        self.previousStrength = previousStrength
        self.token = token
        self.submissionFD = submissionFD
    }

    private func finish(committed: Bool) -> Bool {
        activityLock.lock(); defer { activityLock.unlock() }
        guard active else { return false }
        active = false
        return ledger.finish(self, committed: committed)
    }

    @discardableResult
    public func commit() -> Bool { finish(committed: true) }

    @discardableResult
    public func rollback() -> Bool { finish(committed: false) }

    deinit {
        _ = finish(committed: false)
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

    /// Begin the optional system delivery only after the adapter verified actual eligibility.
    /// The returned reservation orders the platform `add` completion across App/extension and
    /// must be committed or rolled back by the caller.
    public func reserveSystemNotice(_ notice: MemoryFuseFaultNotice) -> MemoryFuseNoticeReservation? {
        ledger.beginReservation(notice.eventID, strength: notice.isConfirmedFuseError ? 2 : 1)
    }

    /// Only the explicit in-App recovery button calls this. It prepares the token and invokes the
    /// caller's explicit tunnel start. The in-App banner stays until reconciliation confirms that
    /// the newly armed session is actually connected; merely accepting the start is not enough.
    public func reconnectManually(start: (_ options: [String: NSObject]) throws -> Void) throws {
        let options = try MemoryFuseManualRecovery.makeStartOptions(store: store)
        try start(options)
    }
}
