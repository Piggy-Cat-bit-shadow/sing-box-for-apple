#if os(iOS)
    import Foundation
    import Library
    import UIKit
    import UserNotifications

    /// One serial submission lane inside the containing App. The reservation owns a cross-process
    /// file lock through the platform add completion, so neither this process nor the extension
    /// can complete an older-strength notice after a newer one.
    private let memoryFuseNotificationSubmissionQueue = DispatchQueue(
        label: "top.jiejie12131.jiejiebox.app-memory-fuse-notice", qos: .userInitiated
    )

    /// iOS adapter for the memory-fuse App policy. It is intentionally not a singleton;
    /// ApplicationDelegate remains the single system notification delegate and forwards
    /// memory-fuse presentation decisions here.
    @MainActor
    public final class MemoryFuseNotificationAdapter: NSObject, UNUserNotificationCenterDelegate {
        private let center: UNUserNotificationCenter
        public private(set) var policy = MemoryFuseNotificationPolicy()

        public init(center: UNUserNotificationCenter = .current()) {
            self.center = center
            super.init()
        }

        public func updatePurposeAccepted(_ accepted: Bool) {
            policy.purposeNoticeAccepted = accepted
        }

        /// Restores a previously saved user choice without prompting. Permission/settings are
        /// refreshed from Apple's state afterward; only the opt-in/purpose choice is remembered.
        public func restoreUserChoice(enabled: Bool, purposeAccepted: Bool) {
            policy = MemoryFuseNotificationPolicy(
                userEnabled: enabled,
                purposeNoticeAccepted: purposeAccepted,
                permission: .notDetermined,
                settings: policy.settings
            )
        }

        public func refreshAuthorization() async {
            let settings = await center.notificationSettings()
            let status: MemoryFuseNotificationPermission
            switch settings.authorizationStatus {
            case .notDetermined: status = .notDetermined
            case .denied: status = .denied
            case .authorized: status = .authorized
            case .provisional: status = .provisional
            case .ephemeral: status = .ephemeral
            @unknown default: status = .denied
            }
            policy.applyPermission(status)
            policy.applySettings(MemoryFuseNotificationSettings(
                alertsEnabled: settings.alertSetting == .enabled,
                soundsEnabled: settings.soundSetting == .enabled,
                notificationCenterEnabled: settings.notificationCenterSetting == .enabled
            ))
        }

        /// Only an explicit user enable action with accepted purpose reaches Apple's prompt.
        /// Existing denied/authorized/provisional/ephemeral states are never silently re-prompted.
        @discardableResult
        public func userSetEnabled(_ enabled: Bool) async -> Bool {
            let shouldRequest = policy.userSetEnabled(enabled)
            guard shouldRequest else { return false }
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                NSLog("[JiejieBox] memory-fuse notification authorization request failed: \(error.localizedDescription)")
            }
            await refreshAuthorization()
            return true
        }

        public func openSystemSettingsURL() -> URL? {
            guard policy.shouldOfferSystemSettings else { return nil }
            if #available(iOS 16.0, *) {
                return URL(string: UIApplicationOpenNotificationSettingsURLString)
            }
            return URL(string: UIApplication.openSettingsURLString)
        }

        public func foregroundOptions() -> UNNotificationPresentationOptions {
            let wanted = policy.presentationOptions
            var options: UNNotificationPresentationOptions = []
            if wanted.banner { options.insert(.banner) }
            if wanted.list { options.insert(.list) }
            if wanted.sound { options.insert(.sound) }
            return options
        }

        /// Notification delivery is optional. Refresh actual Apple authorization BEFORE claiming
        /// the cross-process submission reservation. Reservation, add completion, commit and
        /// rollback run on a private serial queue, never on the MainActor or in a synchronous Go
        /// callback. A rejected submission rolls back only pending state so retry remains possible.
        @discardableResult
        public func deliver(_ notice: MemoryFuseFaultNotice,
                            ledger: MemoryFuseNoticeLedger) async -> Bool
        {
            await refreshAuthorization()
            guard policy.canDeliverSystemNotice else { return false }
            let strength = notice.isConfirmedFuseError ? 2 : 1
            let sound = policy.presentationOptions.sound
            return await withCheckedContinuation { continuation in
                memoryFuseNotificationSubmissionQueue.async {
                    guard let reservation = ledger.beginReservation(notice.eventID, strength: strength) else {
                        continuation.resume(returning: true)
                        return
                    }
                    let content = UNMutableNotificationContent()
                    content.title = notice.title
                    content.body = notice.appMessage
                    content.sound = sound ? .default : nil
                    content.userInfo = ["memoryFuseEventID": notice.eventID]
                    let request = UNNotificationRequest(
                        identifier: "memory-fuse-\(notice.eventID)", content: content, trigger: nil
                    )
                    UNUserNotificationCenter.current().add(request) { error in
                        if let error {
                            _ = reservation.rollback()
                            // The in-App notice and manual recovery path remain available.
                            NSLog("[JiejieBox] memory-fuse notification delivery failed: \(error.localizedDescription)")
                            continuation.resume(returning: false)
                        } else {
                            _ = reservation.commit()
                            continuation.resume(returning: true)
                        }
                    }
                }
            }
        }

        public func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification) async -> UNNotificationPresentationOptions {
            foregroundOptions()
        }
    }
#endif
