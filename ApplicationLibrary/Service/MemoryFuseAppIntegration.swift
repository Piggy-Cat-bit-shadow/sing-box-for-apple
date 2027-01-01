#if os(iOS)
    import Combine
    import Library
    import Network
    import NetworkExtension
    import UIKit
    import UserNotifications

    /// App-side lifecycle owner for the memory-fuse recovery UI. It is available when the
    /// iOS feature switch is enabled; callers retain their existing lifecycle when unavailable.
    @MainActor
    public final class MemoryFuseAppIntegration: ObservableObject {
        public static let shared = MemoryFuseAppIntegration()

        @Published public private(set) var notice: MemoryFuseFaultNotice?
        @Published public private(set) var permission: MemoryFuseNotificationPermission = .notDetermined
        @Published public private(set) var presentationOptions: MemoryFusePresentationOptions = .none
        @Published public private(set) var needsSystemSettings = false
        @Published public private(set) var notificationsEnabled = false
        @Published public private(set) var purposeAccepted = false
        @Published public private(set) var isReconnecting = false
        @Published public var errorMessage: String?

        private let store = MemoryFuseProtectionStore()
        private let coordinator: MemoryFuseAppCoordinator
        private let adapter = MemoryFuseNotificationAdapter()
        private let notificationOptIn = MemoryFuseNotificationOptInStore()
        private var observers: [NSObjectProtocol] = []
        private var bootstrapped = false
        // Strongly retain the selected product profile loaded from NETunnelProviderManager. The
        // lifecycle singleton binds one actual connection, not NEVPNManager.shared().connection.
        private var boundProfile: ExtensionProfile?

        private static let enabledDefaultsKey = "JiejieBox.MemoryFuse.notificationsUserEnabled"
        private static let purposeDefaultsKey = "JiejieBox.MemoryFuse.notificationsPurposeAccepted"

        private init() {
            coordinator = MemoryFuseAppCoordinator(
                store: store,
                ledger: MemoryFuseNoticeLedger(directory: FilePath.sharedDirectory)
            )
        }

        public var isAvailable: Bool { MemoryFusePolicy.consumerIntegrationEnabled }
        public var purposeText: String { MemoryFuseUserNotice.notificationPurpose }
        public var abnormalExitText: String { MemoryFuseUserNotice.abnormalExitAndManualRecovery }
        public var directTrafficText: String { MemoryFuseUserNotice.temporaryDirectTraffic }

        public var settingsURL: URL? { needsSystemSettings ? adapter.openSystemSettingsURL() : nil }

        public var permissionSummary: String {
            switch permission {
            case .notDetermined: return "Notifications have not been requested. Enabling is optional."
            case .denied: return "Notifications are denied in iOS Settings. In-App safety messages still appear."
            case .authorized: return "System notifications are authorized; presentation follows your iOS settings."
            case .provisional: return "Provisional notifications follow the alert, sound and notification-center settings."
            case .ephemeral: return "Temporary notifications follow the alert, sound and notification-center settings."
            }
        }

        /// Called at cold launch. Registers only when the feature is enabled.
        public func bootstrap(profile: ExtensionProfile? = nil) async {
            guard isAvailable else { return }
            if let profile { boundProfile = profile }
            if boundProfile == nil {
                // AppDelegate bootstraps before a SwiftUI view exists. Resolve the product's actual
                // NETunnelProviderManager profile so durable fused state can still be shown even
                // before the More/Recovery screen supplies its already-loaded environment profile.
                boundProfile = try? await ExtensionProfile.load()
            }
            let defaults = UserDefaults.standard
            notificationsEnabled = defaults.bool(forKey: Self.enabledDefaultsKey)
            purposeAccepted = defaults.bool(forKey: Self.purposeDefaultsKey)
            _ = notificationOptIn.save(enabled: notificationsEnabled, purposeAccepted: purposeAccepted)
            coordinator.updateNotificationPurposeAccepted(purposeAccepted)
            adapter.restoreUserChoice(enabled: notificationsEnabled, purposeAccepted: purposeAccepted)
            registerObserversIfNeeded()
            await refreshNotificationState()
            await reconcile(.coldLaunch, profile: profile)
        }

        private func registerObserversIfNeeded() {
            guard observers.isEmpty else { return }
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.reconcile(.foreground) }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: NSNotification.Name.NEVPNStatusDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    guard let self else { return }
                    guard let source = notification.object as? NEVPNConnection,
                          source === self.boundProfile?.currentConnection
                    else { return }
                    await self.reconcile(.statusChange)
                }
            })
        }

        public func setPurposeAccepted(_ accepted: Bool) {
            guard isAvailable else { return }
            purposeAccepted = accepted
            UserDefaults.standard.set(accepted, forKey: Self.purposeDefaultsKey)
            _ = notificationOptIn.save(enabled: notificationsEnabled, purposeAccepted: accepted)
            coordinator.updateNotificationPurposeAccepted(accepted)
            adapter.updatePurposeAccepted(accepted)
            if !accepted {
                Task { @MainActor in await self.setNotificationsEnabled(false) }
            }
        }

        /// User-facing toggle. Permission is requested only when the purpose notice is accepted,
        /// the user enabled notifications, and Apple currently reports notDetermined.
        public func setNotificationsEnabled(_ enabled: Bool) async {
            guard isAvailable else { return }
            guard !enabled || purposeAccepted else {
                notificationsEnabled = false
                return
            }
            notificationsEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: Self.enabledDefaultsKey)
            _ = notificationOptIn.save(enabled: enabled, purposeAccepted: purposeAccepted)
            coordinator.updateNotificationPurposeAccepted(purposeAccepted)
            _ = coordinator.userSetNotificationsEnabled(enabled)
            adapter.updatePurposeAccepted(purposeAccepted)
            _ = await adapter.userSetEnabled(enabled)
            await refreshNotificationState()
        }

        public func refreshNotificationState() async {
            guard isAvailable else { return }
            await adapter.refreshAuthorization()
            let policy = adapter.policy
            permission = policy.permission
            presentationOptions = policy.presentationOptions
            needsSystemSettings = policy.shouldOfferSystemSettings
            notificationsEnabled = policy.userEnabled
            purposeAccepted = policy.purposeNoticeAccepted
            coordinator.updateNotificationAuthorization(policy.permission)
            coordinator.updateNotificationSettings(policy.settings)
        }

        /// NetworkExtension disconnect errors are read only on an actual disconnected status
        /// change. On iOS15 the durable App-Group fuse/unconfirmed record is authoritative.
        private func freshDisconnectError(for connection: NEVPNConnection) async -> NSError? {
            guard connection.status == .disconnected else { return nil }
            #if os(iOS)
                if #available(iOS 16.0, *) {
                    return await withCheckedContinuation { continuation in
                        connection.fetchLastDisconnectError { error in
                            continuation.resume(returning: error as NSError?)
                        }
                    }
                }
            #endif
            return nil
        }

        /// `profile` is the selected product ExtensionProfile (the one loaded from
        /// NETunnelProviderManager). All status reads and disconnect errors are bound to its actual
        /// connection, never the unrelated NEVPNManager.shared().connection instance.
        public func reconcile(_ trigger: MemoryFuseReconcileTrigger, profile: ExtensionProfile? = nil) async {
            guard isAvailable else { return }
            if let profile { boundProfile = profile }
            let profileSnapshot = boundProfile
            let connection = profileSnapshot?.currentConnection
            let status = connection?.status ?? .invalid
            // Connecting counts as active so a just-accepted manual recovery is not immediately
            // reclassified as an unconfirmed exit before NetworkExtension reaches connected.
            let active = status == .connecting || status == .connected || status == .reasserting || status == .disconnecting
            let connected = status == .connected
            var error: NSError?
            if trigger == .statusChange, let connection {
                error = await freshDisconnectError(for: connection)
            }
            // The disconnect-error fetch suspends. Recheck the selected profile identity, its actual
            // connection object and the status before attributing that error or active state.
            guard profileSnapshot === boundProfile,
                  profileSnapshot?.currentConnection === connection,
                  (connection?.status ?? .invalid) == status
            else { return }
            let deliverableNotice = coordinator.reconcile(
                trigger: trigger,
                tunnelIsActive: active,
                userStopped: false,
                tunnelIsConnected: connected,
                lastDisconnectErrorDomain: error?.domain,
                lastDisconnectErrorCode: error?.code,
                lastDisconnectErrorIsFresh: trigger == .statusChange && error != nil,
                connectionKnown: connection != nil
            )
            // Durable in-App state is always reflected, including on a deduped cold launch.
            notice = coordinator.notice
            if let deliverableNotice {
                // The adapter refreshes real authorization before reserving; a failed platform
                // submission releases the reservation for later reconciliation. In-App notice
                // above is already published and independent from optional delivery.
                _ = await adapter.deliver(
                    deliverableNotice,
                    reserve: { [coordinator] _ in coordinator.reserveSystemNotice(deliverableNotice) },
                    rollback: { [coordinator] strength, previous in
                        coordinator.rollbackSystemNotice(
                            deliverableNotice,
                            strength: strength,
                            previousStrength: previous
                        )
                    }
                )
            }
        }

        /// Explicit user action only. prepareManualRecoveryToken does not itself clear protection;
        /// the extension consumes the one-time option from this specific start call.
        public func reconnectManually(profile: ExtensionProfile?) async {
            guard isAvailable, !isReconnecting, let profile else { return }
            isReconnecting = true
            errorMessage = nil
            defer { isReconnecting = false }
            do {
                let options = try MemoryFuseManualRecovery.makeStartOptions(store: store)
                guard let token = options[MemoryFusePolicy.recoveryOptionKey] as? String else {
                    errorMessage = "The one-time recovery token could not be prepared."
                    return
                }
                try await profile.start(memoryFuseRecoveryToken: token)
                // Keep the fault banner through acceptance and connecting. A later reconcile clears
                // it only when the newly armed protection session reports actually connected.
            } catch {
                // Keep the fault notice visible. A failed start may still leave the record fused.
                errorMessage = error.localizedDescription
            }
        }

        /// ApplicationDelegate remains the single UNUserNotificationCenter delegate. It forwards
        /// only memory-fuse notifications here; every other notification keeps its existing rule.
        public func foregroundOptions(for notification: UNNotification) async -> UNNotificationPresentationOptions? {
            guard isAvailable else { return nil }
            guard (notification.request.content.userInfo["memoryFuseEventID"] as? String) != nil else {
                return nil
            }
            await refreshNotificationState()
            return adapter.foregroundOptions()
        }
    }

    #endif
