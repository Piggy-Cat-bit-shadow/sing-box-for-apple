import Foundation

/// App-facing state for the staged memory-fuse feature. Pure Foundation so host tests can exercise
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
    public let title: String
    public let appMessage: String
    public let directTrafficWarning: String
    public let canReconnectManually: Bool
    public let isConfirmedFuseError: Bool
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
                          lastDisconnectErrorIsFresh: Bool) -> MemoryFuseFaultNotice?
    {
        guard !userStopped, !tunnelIsActive else { return nil }
        let fixedError = lastDisconnectErrorIsFresh
            && lastDisconnectErrorDomain == MemoryFusePolicy.errorDomain
            && lastDisconnectErrorCode == MemoryFusePolicy.errorCode
        guard fixedError || (protection?.protectionActive == true) || (protection?.manualRecoveryRequired == true)
        else { return nil }
        let confirmedFuse = fixedError || protection?.manualRecoveryRequired == true
        let eventID: String
        if confirmedFuse {
            eventID = protection?.fuseEventID ?? "memory-fuse-system-error:\(protection?.sessionID ?? "no-session")"
        } else {
            // Armed record left behind without a confirmed normal stop: a crash or unconfirmed end
            // is conservatively treated as abnormal, but never fabricated as a memory fuse event.
            eventID = "unconfirmed-end:\(protection?.sessionID ?? "no-session")"
        }
        let title = confirmedFuse ? "VPN stopped to protect memory" : "VPN did not finish shutting down"
        var detail: String
        if confirmedFuse, let bytes = protection?.fuseFootprintBytes, bytes > 0 {
            let mib = bytes / (1024 * 1024)
            detail = "JiejieBox stopped the VPN after physical memory use reached its safety limit (\(mib) MiB). Automatic reconnect stays paused until you choose Reconnect manually."
        } else if confirmedFuse {
            detail = "JiejieBox stopped the VPN at its memory safety limit. Automatic reconnect stays paused until you choose Reconnect manually."
        } else {
            detail = "The last VPN session ended without a confirmed normal stop. Automatic reconnect stays paused until you choose Reconnect manually."
        }
        let warning = "The VPN is disconnected. Traffic may go directly to the internet until you reconnect."
        return MemoryFuseFaultNotice(
            eventID: eventID,
            title: title,
            appMessage: detail + "\n\n" + warning,
            directTrafficWarning: warning,
            canReconnectManually: true,
            isConfirmedFuseError: confirmedFuse
        )
    }
}

/// Persistent one-notice-per-event ledger. The event ID changes for each fuse/unconfirmed session;
/// repeated notifications, foreground/status reconciliation and cold launches cannot duplicate it.
public final class MemoryFuseNoticeLedger: @unchecked Sendable {
    private let url: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(directory: URL = FilePath.sharedDirectory, fileManager: FileManager = .default) {
        url = directory.appendingPathComponent("memory_fuse_notice_ledger.json")
        self.fileManager = fileManager
    }

    private struct State: Codable { var presentedEventIDs: [String] }

    public func claim(_ eventID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var state = State(presentedEventIDs: [])
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(State.self, from: data) {
            state = decoded
        }
        guard !state.presentedEventIDs.contains(eventID) else { return false }
        state.presentedEventIDs.append(eventID)
        // Keep a small recent set; events are unique, so old IDs cannot recur legitimately.
        if state.presentedEventIDs.count > 32 { state.presentedEventIDs.removeFirst(state.presentedEventIDs.count - 32) }
        guard let data = try? JSONEncoder().encode(state) else { return false }
        try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])) != nil else { return false }
        return true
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
        "Enable notifications only if you want JiejieBox to tell you while it is in the foreground when the VPN stops for a memory-fuse or unconfirmed-end safety recovery. Notifications are optional; the in-app fault message and manual Reconnect action remain available if you deny permission."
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
    /// Returns a notice only once per event; system delivery is gated by notificationPolicy while
    /// `notice`/the returned appMessage is always available for in-App fault UI even when denied.
    public func reconcile(trigger: MemoryFuseReconcileTrigger, tunnelIsActive: Bool, userStopped: Bool,
                          lastDisconnectErrorDomain: String? = nil, lastDisconnectErrorCode: Int? = nil,
                          lastDisconnectErrorIsFresh: Bool = false) -> MemoryFuseFaultNotice?
    {
        let protection = try? store.read()
        let record = protection ?? nil
        guard let notice = reconciler.reconcile(
            trigger: trigger, tunnelIsActive: tunnelIsActive, userStopped: userStopped,
            protection: record, lastDisconnectErrorDomain: lastDisconnectErrorDomain,
            lastDisconnectErrorCode: lastDisconnectErrorCode, lastDisconnectErrorIsFresh: lastDisconnectErrorIsFresh
        ) else { return nil }
        guard ledger.claim(notice.eventID) else { return nil }
        lock.lock(); currentNotice = notice; lock.unlock()
        return notice
    }

    public func dismissNotice() { lock.lock(); currentNotice = nil; lock.unlock() }

    /// Only the explicit in-App recovery button calls this. It prepares the token, invokes the
    /// caller's explicit tunnel start (passing options into startVPNTunnel), and only clears the
    /// internal fault banner once the start call accepted the options without throwing.
    public func reconnectManually(start: (_ options: [String: NSObject]) throws -> Void) throws {
        let options = try MemoryFuseManualRecovery.makeStartOptions(store: store)
        try start(options)
        dismissNotice()
    }
}
