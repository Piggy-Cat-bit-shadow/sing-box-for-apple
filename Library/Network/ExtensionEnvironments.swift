import Combine
import Foundation
import Perception
import SwiftUI
import os
#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

private let logger = Logger(category: "ExtensionEnvironments")

public struct AlertState: Equatable {
    public var title: String
    public var message: String
    public var primaryButton: ButtonState?
    public var secondaryButton: ButtonState?
    public var onDismiss: (() -> Void)?

    public struct ButtonState: Equatable {
        public var label: String
        public var role: ButtonRole?
        public var action: (() -> Void)?

        public init(label: String, role: ButtonRole? = nil, action: (() -> Void)? = nil) {
            self.label = label
            self.role = role
            self.action = action
        }

        public static func == (lhs: ButtonState, rhs: ButtonState) -> Bool {
            lhs.label == rhs.label && lhs.role == rhs.role
        }

        public static func `default`(_ label: String, action: (() -> Void)? = nil) -> ButtonState {
            ButtonState(label: label, action: action)
        }

        public static func cancel(_ label: String = String(localized: "Cancel"), action: (() -> Void)? = nil) -> ButtonState {
            ButtonState(label: label, role: .cancel, action: action)
        }

        public static func destructive(_ label: String, action: (() -> Void)? = nil) -> ButtonState {
            ButtonState(label: label, role: .destructive, action: action)
        }
    }

    private static func formatErrorMessage(action: String, error: Error) -> String {
        let normalizedAction = action.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDescription = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let actionText = normalizedAction.isEmpty ? "complete operation" : normalizedAction
        if normalizedDescription.isEmpty {
            return "Failed to \(actionText)"
        }
        return "Failed to \(actionText)\n\(normalizedDescription)"
    }

    private static func copyErrorMessage(_ text: String) {
        #if canImport(UIKit) && !os(tvOS)
            UIPasteboard.general.string = text
        #elseif canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private static var supportsErrorCopy: Bool {
        #if canImport(UIKit) && !os(tvOS)
            true
        #elseif canImport(AppKit)
            true
        #else
            false
        #endif
    }

    public init(action: String, error: Error, dismiss: (() -> Void)? = nil) {
        let errorMessage = Self.formatErrorMessage(action: action, error: error)
        self.init(errorMessage: errorMessage, dismiss: dismiss)
        if Self.supportsErrorCopy {
            primaryButton = .default(String(localized: "Copy")) {
                Self.copyErrorMessage(errorMessage)
            }
            secondaryButton = .default(String(localized: "Ok"), action: dismiss)
        }
    }

    public init(errorMessage: String, dismiss: (() -> Void)? = nil) {
        title = String(localized: "Error")
        message = errorMessage
        if Self.supportsErrorCopy {
            primaryButton = .default(String(localized: "Copy")) {
                Self.copyErrorMessage(errorMessage)
            }
            secondaryButton = .default(String(localized: "Ok"), action: dismiss)
        } else {
            primaryButton = .default(String(localized: "Ok"), action: dismiss)
            secondaryButton = nil
        }
        onDismiss = nil
    }

    public init(title: String, message: String, dismissButton: ButtonState? = nil) {
        self.title = title
        self.message = message
        primaryButton = dismissButton ?? .default(String(localized: "Ok"))
        secondaryButton = nil
        onDismiss = nil
    }

    public init(title: String, message: String, primaryButton: ButtonState, secondaryButton: ButtonState) {
        self.title = title
        self.message = message
        self.primaryButton = primaryButton
        self.secondaryButton = secondaryButton
        onDismiss = nil
    }

    public init(title: String, message: String, primaryButton: ButtonState, secondaryButton: ButtonState, onDismiss: @escaping () -> Void) {
        self.title = title
        self.message = message
        self.primaryButton = primaryButton
        self.secondaryButton = secondaryButton
        self.onDismiss = onDismiss
    }

    public static func == (lhs: AlertState, rhs: AlertState) -> Bool {
        lhs.title == rhs.title && lhs.message == rhs.message &&
            lhs.primaryButton == rhs.primaryButton && lhs.secondaryButton == rhs.secondaryButton
    }
}

public extension View {
    func alert(_ binding: Binding<AlertState?>) -> some View {
        alert(
            binding.wrappedValue?.title ?? "",
            isPresented: Binding(
                get: { binding.wrappedValue != nil },
                set: { newValue, _ in
                    if !newValue {
                        binding.wrappedValue?.onDismiss?()
                        binding.wrappedValue = nil
                    }
                }
            ),
            presenting: binding.wrappedValue
        ) { alertState in
            if let secondary = alertState.secondaryButton {
                Button(role: alertState.primaryButton?.role) {
                    alertState.primaryButton?.action?()
                } label: {
                    Text(alertState.primaryButton?.label ?? "Ok")
                }
                Button(role: secondary.role) {
                    secondary.action?()
                } label: {
                    Text(secondary.label)
                }
            } else if let primary = alertState.primaryButton {
                Button(role: primary.role) {
                    primary.action?()
                } label: {
                    Text(primary.label)
                }
            }
        } message: { alertState in
            Text(alertState.message)
        }
    }
}

public struct ImportRemoteProfileRequest: Hashable, Identifiable {
    public var id: String {
        url
    }

    public let name: String
    public let url: String

    public init(name: String, url: String) {
        self.name = name
        self.url = url
    }
}

@MainActor
@Perceptible
public class ExtensionEnvironments {
    public let commandClient = CommandClient([.log, .status, .groups, .clashMode])
    public let crashReportManager = CrashReportManager()
    public let oomReportManager = OOMReportManager()
    public let powerReportManager = PowerReportManager()
    public var totalUnreadReportCount: Int {
        crashReportManager.unreadCount + oomReportManager.unreadCount + powerReportManager.unreadCount
    }

    public var taildropUnreadCount = 0
    public var pendingTaildropEndpointTag: String?
    public var toolsBadgeCount: Int {
        totalUnreadReportCount + taildropUnreadCount
    }

    public var extensionProfileLoading = true
    public var extensionProfile: ExtensionProfile?
    /// Why the configuration could not be read, when it could not be.
    ///
    /// The phone page has drawn this line since the port - it returns this value and renders it
    /// under the configuration's name - and **nothing ever set it**, so the two states the page
    /// distinguishes were the same on screen: a configuration that failed to load and a tunnel that
    /// was never installed both arrived as `tunnelIsInstalled == false`.
    ///
    /// The real path is `reload()`, where `try? await ExtensionProfile.load()` throws the reason
    /// away. That is the product defect this property exists to close, and closing it for real
    /// means deciding the wording a user should see - so for now only the fixture sets it, which is
    /// what makes `test15ProfileLoadFailure` able to assert the state at all. See
    /// `docs/SNAPSHOT-FIXTURE-CONTRACT.md`.
    ///
    /// Named here without the page's own type name on purpose: this file is shared, the page is
    /// not, and a shared file that names a phone-shell symbol fails `no-reverse-dependency`.
    public var profileLoadFailure: String?
    public var emptyProfiles = false
    public var pendingImportRemoteProfile: ImportRemoteProfileRequest?
    public var remoteServer: RemoteServer?
    /// Set when a remote control session fails: the session is already torn down
    /// (back to local device), and the UI should surface this alert once.
    public var remoteControlAlert: AlertState?
    @PerceptionIgnored private var remoteSessionHadConnected = false

    @PerceptionIgnored public var logSearchText = ""
    @PerceptionIgnored public var connectionSearchText = ""
    @PerceptionIgnored public var groupSearchText = ""

    public let profileUpdate = PassthroughSubject<Void, Never>()
    public let selectedProfileUpdate = PassthroughSubject<Void, Never>()
    public let openSettings = PassthroughSubject<Void, Never>()
    /// Outcome of one selection attempt. `isLatest` answers whether any newer selection was
    /// accepted through this environment, so an older attempt must not replace newer UI feedback.
    public struct ProfileSelectionResult {
        public let error: Error?
        public let isLatest: Bool
    }

    /// Serialises selection, reload and rollback across the dashboard and the menu bar. A later
    /// selection waits here until the current owner has either confirmed its reload or finished
    /// restoring the previous value, so a late failure cannot belong to a newer same-ID choice.
    @PerceptionIgnored private var isProfileSelectionOwned = false
    @PerceptionIgnored private var profileSelectionWaiters: [CheckedContinuation<Void, Never>] = []
    @PerceptionIgnored private var latestProfileSelectionGeneration: UInt64 = 0
    @PerceptionIgnored private var commandClientEvents: AnyCancellable?
    /// Whether a report refresh is running, and whether another one was asked for meanwhile.
    private var reportRefreshGate = ReportRefreshGate()
    /// Which `reload()` call currently owns the answer.
    ///
    /// # Why the profile read needs the same gate the report scans have
    ///
    /// `postReload()` runs on appearance AND when the window becomes active, and the macOS menu bar
    /// calls `reload()` directly, so two reads overlap routinely. `ExtensionProfile.load()` has no
    /// ordering guarantee: the older of two answers can arrive last. The nil answer ("no manager at
    /// all") used to clear an object a newer read had just installed, and a stale failure used to
    /// raise `profileLoadFailure` over a successful newer read - the UI then showed "no tunnel" or
    /// "the configuration could not be read" while a perfectly good profile had just been loaded.
    ///
    /// Every call takes a generation and only the latest one is allowed to write. Nothing is
    /// dropped silently: a superseded read's answer is obsolete because a newer read started after
    /// it, and the newest one is still running or has already published.
    private var reloadGeneration: UInt64 = 0

    public init() {
        commandClientEvents = commandClient.events.sink { [weak self] event in
            guard let self else { return }
            switch event {
            case .connected:
                if remoteServer != nil {
                    remoteSessionHadConnected = true
                }
            case let .error(message):
                handleRemoteControlError(message)
            }
        }
        if Variant.screenshotMode {
            extensionProfileLoading = false
            // The fixture's tunnel profile, unless the case is about there being none.
            // `test18HomeWithoutATunnel` drives the page a new reader sees, and the early return
            // above stops the real lookup from running either way - so "no tunnel installed" has
            // to be stated here rather than reached.
            extensionProfile = Variant.usesMockTunnelProfile ? .mock : nil
            // And the unreadable-configuration line, for the case that asks to see it. The tunnel
            // is installed here on purpose: the page reports a failed read only when it is, which
            // is what keeps the two conditions apart.
            if Variant.uiTestFixtureState == "profileError" {
                profileLoadFailure = String(localized: "The configuration could not be read.")
            }
            commandClient.setupMockData()
        }
    }

    /// Refreshes the state that outlives the app's own memory: the remote session, the tunnel
    /// profile, and the three report archives.
    ///
    /// # Why the report scans are coalesced
    ///
    /// The phone's root calls this from `onAppear` *and* from `scenePhase` becoming active, and both
    /// fire on the same return from the background. Each round is real file I/O - three directory
    /// walks, a metadata read per report, and in the crash archive a content read per report to
    /// decide whether two halves should be merged - and the round on the foreground path is
    /// competing with the first frames the app is trying to draw. `ReportRefreshGate` lets one round
    /// run and remembers that another was asked for, so the second trigger becomes one follow-up
    /// round rather than a second scan started beside the first. Nothing is dropped: a request made
    /// while a scan is running gets a round of its own immediately afterwards.
    public func postReload() {
        Task {
            await restoreRemoteControl()
            await reload()
            await refreshReports()
        }
    }

    /// The report archives, at most one round at a time.
    private func refreshReports() async {
        guard reportRefreshGate.begin() else {
            return
        }
        var isAnotherRoundOwed = true
        while isAnotherRoundOwed {
            await crashReportManager.refresh()
            await oomReportManager.refresh()
            await powerReportManager.refresh()
            isAnotherRoundOwed = reportRefreshGate.end()
        }
    }

    @PerceptionIgnored private var remoteControlRestored = false
    private func restoreRemoteControl() async {
        // Remote control is not available on tvOS.
        #if !os(tvOS)
            if Variant.screenshotMode {
                return
            }
            guard !remoteControlRestored else { return }
            remoteControlRestored = true
            let serverID = await SharedPreferences.activeRemoteServerID.get()
            guard serverID != 0, remoteServer == nil else { return }
            guard let server = try? await RemoteServerManager.get(serverID) else {
                await SharedPreferences.activeRemoteServerID.set(0)
                return
            }
            enterRemoteControl(server)
        #endif
    }

    public func reload() async {
        if Variant.screenshotMode {
            return
        }
        reloadGeneration &+= 1
        let generation = reloadGeneration
        do {
            let newProfile = try await ExtensionProfile.load()
            guard generation == reloadGeneration else {
                logger.debug("dropping a profile read that a newer one has superseded")
                return
            }
            if let newProfile {
                if extensionProfile == nil || extensionProfile?.status == .invalid {
                    newProfile.register()
                    extensionProfile = newProfile
                }
                extensionProfileLoading = false
                profileLoadFailure = nil
            } else {
                // `load()` answers nil when there is no manager at all, which is "no tunnel
                // installed" - not a failure to read one.
                extensionProfile = nil
                extensionProfileLoading = false
                profileLoadFailure = nil
            }
        } catch {
            // # Why this catch exists
            //
            // It was `if let newProfile = try? await ExtensionProfile.load()`, and the `try?` threw
            // the reason away: a reader who had a VPN configuration that could not be read saw
            // exactly what a reader with no configuration sees. `profileLoadFailure` was declared
            // for this and nothing ever set it outside the screenshot fixture, so the page's
            // "the configuration could not be read" line could not appear in the real product.
            //
            // The profile object that was already loaded is deliberately left in place: a failed
            // re-read says nothing about the tunnel it describes, and dropping it would turn a
            // transient preferences error into "no VPN installed".
            //
            // This branch is gated as well: an older read failing after a newer one succeeded must
            // not put the failure line back over the profile that newer read installed.
            guard generation == reloadGeneration else {
                logger.debug("dropping a profile read failure that a newer read has superseded")
                return
            }
            extensionProfileLoading = false
            profileLoadFailure = String(localized: "The configuration could not be read.")
            logger.error("could not load the tunnel profile: \(error.localizedDescription)")
        }
    }

    /// Whether a service daemon (local extension or remote server) is available
    /// for command client calls.
    public var serviceAvailable: Bool {
        if remoteServer != nil {
            return true
        }
        return extensionProfile?.status.isConnectedStrict == true
    }

    public func connect() {
        if Variant.screenshotMode {
            return
        }
        if remoteServer != nil {
            if !commandClient.isConnected {
                commandClient.connect()
            }
            return
        }
        guard let profile = extensionProfile else {
            return
        }
        if profile.status.isConnected, !commandClient.isConnected {
            commandClient.connect()
        }
    }

    public func enterRemoteControl(_ server: RemoteServer) {
        CommandTarget.setRemoteServer(server)
        remoteServer = server
        remoteSessionHadConnected = false
        commandClient.disconnect()
        commandClient.connect()
        Task {
            await SharedPreferences.activeRemoteServerID.set(server.mustID)
        }
    }

    public func exitRemoteControl() {
        guard remoteServer != nil else {
            return
        }
        CommandTarget.setRemoteServer(nil)
        remoteServer = nil
        remoteSessionHadConnected = false
        commandClient.disconnect()
        connect()
        Task {
            await SharedPreferences.activeRemoteServerID.set(0)
        }
    }

    /// Selects a profile, applies it when connected, and restores it on failure, as one owned
    /// operation shared by both the dashboard and the menu bar.
    ///
    /// Ownership spans the initial read/write, the reload and any rollback. A newer selection
    /// waits for the current owner, so it cannot persist C (and even return to B) before the old
    /// B attempt has finished. Once B has failed and restored A, the newer C or B becomes owner
    /// and reads the actual restored value. The value CAS below remains as a guard against
    /// non-selection preference writers; operation ownership prevents a newer selection from
    /// ever being mistaken for the old attempt merely because both persisted the same ID.
    ///
    /// - Returns: the reload error, if any, and whether this was still the newest accepted choice.
    public func selectProfile(_ profileID: Int64, profile: ExtensionProfile?) async -> ProfileSelectionResult {
        latestProfileSelectionGeneration &+= 1
        let generation = latestProfileSelectionGeneration
        await acquireProfileSelectionOwnership()
        defer { releaseProfileSelectionOwnership() }
        let previousProfileID = await SharedPreferences.selectedProfileID.get()
        await SharedPreferences.selectedProfileID.set(profileID)
        selectedProfileUpdate.send()

        var failure: Error?
        if previousProfileID != profileID, let profile, profile.status.isConnected {
            do {
                try await profile.reloadService()
            } catch {
                await restoreSelectedProfile(written: profileID, to: previousProfileID)
                failure = error
            }
        }
        return ProfileSelectionResult(
            error: failure,
            isLatest: generation == latestProfileSelectionGeneration
        )
    }

    private func acquireProfileSelectionOwnership() async {
        if !isProfileSelectionOwned {
            isProfileSelectionOwned = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.profileSelectionWaiters.append(continuation)
        }
    }

    private func releaseProfileSelectionOwnership() {
        if profileSelectionWaiters.isEmpty {
            isProfileSelectionOwned = false
            return
        }
        let next = profileSelectionWaiters.removeFirst()
        next.resume()
    }

    /// Puts the persisted profile selection back, but only while the value this attempt wrote is
    /// still the persisted one. Called only by the serialized selection operation above.
    ///
    /// # Why ownership, and not "this call failed"
    ///
    /// Both entries that switch the configuration - the dashboard and the macOS menu bar - save the
    /// selection *before* they apply it, because `ExtensionProfile.reloadService()` reads the
    /// selection out of the preferences and would otherwise apply the configuration the reader just
    /// left. The cost of that order is a selection that was saved but whose apply was refused, and
    /// that cost used to be paid by the user: the page named one configuration while the tunnel kept
    /// running another.
    ///
    /// The restore is guarded by ownership rather than by "this call failed": it happens only while
    /// the persisted value is still the one this call wrote. A reader who has already chosen C while
    /// B's apply was failing must not be moved back to A by B finishing late; the last accepted
    /// selection wins.
    ///
    /// There is exactly one implementation so that the two entries cannot disagree about what a
    /// refused switch means - they used to: the dashboard restored the selection and the menu bar
    /// did not, so the same failure left two different states in the same product.
    ///
    /// - Returns: whether the previous selection was put back.
    @discardableResult
    private func restoreSelectedProfile(written: Int64, to previous: Int64) async -> Bool {
        guard previous != 0, previous != written else {
            return false
        }
        do {
            let restored = try await SharedPreferences.selectedProfileID.compareAndSet(
                expected: written,
                newValue: previous
            )
            if restored {
                selectedProfileUpdate.send()
            }
            return restored
        } catch {
            logger.error("restore selected profile error: \(error)")
            return false
        }
    }

    private func handleRemoteControlError(_ message: String) {
        guard let server = remoteServer else {
            return
        }
        let description = remoteSessionHadConnected
            ? "Disconnected from remote server \(server.displayName)"
            : "Failed to connect to remote server \(server.displayName)"
        exitRemoteControl()
        remoteControlAlert = AlertState(errorMessage: "\(description)\n\(message)")
    }
}
