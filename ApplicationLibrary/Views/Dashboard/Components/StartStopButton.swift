import Library
import NetworkExtension
import Perception
import SwiftUI

@MainActor
public struct StartStopButton: View {
    @EnvironmentModel private var environments: ExtensionEnvironments
    private let showsRuntimeDuration: Bool

    public init(showsRuntimeDuration: Bool = false) {
        self.showsRuntimeDuration = showsRuntimeDuration
    }

    public var body: some View {
        WithPerceptionTracking {
            Group {
                if let profile = environments.extensionProfile {
                    ToggleConnectionButton(showsRuntimeDuration: showsRuntimeDuration)
                        .environmentModel(profile)
                } else {
                    Button {} label: {
                        #if os(tvOS)
                            Image(systemName: "play.fill")
                        #else
                            Label("Start", systemImage: "play.fill")
                        #endif
                    }
                    .labelStyle(.iconOnly)
                    .disabled(true)
                }
            }
            .disabled(environments.emptyProfiles)
        }
    }

    private struct ToggleConnectionButton: View {
        @EnvironmentModel private var environments: ExtensionEnvironments
        @EnvironmentModel private var profile: ExtensionProfile
        @State private var alert: AlertState?
        @State private var isStarting = false
        /// When the current transition began, or nil when the tunnel is not moving.
        ///
        /// Used only to tell "still making progress" from "stopped moving". A healthy start or stop
        /// finishes in a second or two, so the exit below stays invisible for those; this is not a
        /// timeout that fails the operation, just the point at which the reader is offered a way out.
        @State private var busySince: Date?
        /// A stop request this control has already submitted and not yet seen answered.
        @State private var isStopping = false
        /// Incremented for every press and every profile replacement. Only the newest operation may
        /// change this control or raise its error when its asynchronous work finishes.
        @State private var operationGeneration: UInt64 = 0
        /// The clock the stall check reads, so it needs no second timer.
        @State private var currentTime = Date()
        #if os(iOS)
            @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        #endif
        let showsRuntimeDuration: Bool

        /// How long a transition may look like progress before the exit is offered.
        ///
        /// The same grace period the phone's control uses: above every normal transition and below
        /// the point where a reader concludes the app has hung.
        private static let emergencyGracePeriod: TimeInterval = 6

        /// The transition the tunnel is in, if it is in one.
        ///
        /// One condition for the body that draws the working state, the stall check, and the clock:
        /// the local attempt plus the two transitions the system reports. Until this existed the Mac
        /// entry had only the local attempt, so a tunnel stuck in `.connecting` or `.disconnecting`
        /// looked idle and the control stayed a toggle that could send the opposite request.
        private var isBusy: Bool {
            isStarting || isStopping || profile.status == .connecting || profile.status == .disconnecting
        }

        /// Whether the transition has stopped looking like progress.
        private var isTransitionStalled: Bool {
            guard isBusy, !Variant.screenshotMode, let busySince else {
                return false
            }
            return currentTime.timeIntervalSince(busySince) >= Self.emergencyGracePeriod
        }

        /// Whether anything this button draws depends on the clock.
        ///
        /// Only on the Mac: the phone's two variants keep the shape this control has always had, and
        /// the phone's own page uses the Hako control anyway. In screenshot mode the tick is frozen
        /// on purpose, and a fixture has no tunnel to be stuck in.
        private var tracksTime: Bool {
            #if os(macOS)
                guard !Variant.screenshotMode else { return false }
                return isBusy
            #else
                return false
            #endif
        }

        /// Whether pressing the shared button may send a request right now.
        private var canAct: Bool {
            #if os(macOS)
                if isTransitionStalled {
                    // The one exit a transition that stopped moving needs, and it is a stop.
                    return !isStopping
                }
                if isBusy {
                    // A transition is in flight: this is not a toggle until it settles, so a second
                    // press cannot read "not connected" and start what is stopping.
                    return false
                }
            #endif
            return profile.status.isEnabled
        }

        var body: some View {
            WithPerceptionTracking {
            Button {
                // Capture the profile and intent synchronously on the main actor. The task never
                // re-reads either from the live environment to decide what the press meant.
                let isStalled = isTransitionStalled
                let capturedProfile = profile
                let isEnabled = isStalled ? false : !capturedProfile.status.isConnected
                operationGeneration &+= 1
                let generation = operationGeneration
                Task {
                    if isStalled {
                        await requestStop(profile: capturedProfile, generation: generation)
                    } else {
                        await switchProfile(isEnabled, profile: capturedProfile, generation: generation)
                    }
                }
            } label: {
                #if os(macOS)
                    if isBusy, isTransitionStalled {
                        // The emergency exit. Its action is always `stop()`, never the toggle,
                        // because a toggle evaluated in `.disconnecting` reads "not connected" and
                        // would *start* the tunnel the reader is trying to leave.
                        Label("Disconnect", systemImage: "power")
                    } else if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        toggleLabel
                    }
                #else
                    toggleLabel
                #endif
            }
            .labelStyle(.iconOnly)
            #if os(iOS)
                .modifier(PrimaryTintModifier())
            #endif
                .disabled(!canAct)
                .alert($alert)
                .onChangeCompat(of: profile.status) { status in
                    let generation = operationGeneration
                    Task { @MainActor in
                        guard generation == operationGeneration else { return }
                        #if os(macOS)
                            // A status notification means the system has answered whatever was in
                            // flight, one way or another. Clearing the flag here keeps a request
                            // that outlived its usefulness from leaving the emergency exit disabled.
                            isStopping = false
                        #endif
                        if isStarting {
                            if status == .disconnected {
                                isStarting = false
                            } else if status.isConnectedStrict {
                                isStarting = false
                                environments.commandClient.connect()
                            }
                        }
                    }
                }
                .onChangeCompat(of: ObjectIdentifier(profile)) { _ in
                    // A replacement owns the control from now on; the old profile's late completion
                    // must not clear flags or raise an alert for the new one.
                    operationGeneration &+= 1
                    isStarting = false
                    isStopping = false
                    currentTime = Date()
                    busySince = isBusy ? currentTime : nil
                }
                // The clock starts and stops with the transition itself, so the grace period is
                // measured from the attempt rather than from the last status notification.
                .onChangeCompat(of: isBusy) { busy in
                    #if os(macOS)
                        Task { @MainActor in
                            busySince = busy ? Date() : nil
                        }
                    #endif
                }
                .task(id: tracksTime) {
                    guard tracksTime else { return }
                    // The initial load can already be connecting/disconnecting, in which case
                    // onChangeCompat(of: isBusy) never fires. Seed the window on first busy sight.
                    if busySince == nil {
                        busySince = Date()
                    }
                    while !Task.isCancelled {
                        currentTime = Date()
                        do {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                        } catch {
                            return
                        }
                    }
                }
            }
        }

        @ViewBuilder
        private var toggleLabel: some View {
            #if os(iOS)
                HStack(spacing: 8) {
                    if showsRuntimeDuration {
                        RuntimeDurationText(profile: profile)
                    }

                    if SidebarLayout.isEnabled(horizontalSizeClass) {
                        Image(systemName: profile.status.isConnected ? "stop.fill" : "play.fill")
                    } else if !profile.status.isConnected {
                        Label("Start", systemImage: "play.fill")
                            .padding(.horizontal, 12)
                    } else {
                        Label("Stop", systemImage: "stop.fill")
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.75), value: profile.status.isConnectedStrict)
            #elseif os(tvOS)
                if !profile.status.isConnected {
                    Image(systemName: "play.fill")
                } else {
                    Image(systemName: "stop.fill")
                }
            #else
                HStack(spacing: 8) {
                    RuntimeDurationText(profile: profile)

                    if !profile.status.isConnected {
                        Label("Start", systemImage: "play.fill")
                    } else {
                        Label("Stop", systemImage: "stop.fill")
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.75), value: profile.status.isConnectedStrict)
            #endif
        }

        private nonisolated func switchProfile(
            _ isEnabled: Bool,
            profile capturedProfile: ExtensionProfile,
            generation: UInt64
        ) async {
            let capturedProfileID = ObjectIdentifier(capturedProfile)
            let maySubmit = await MainActor.run { () -> Bool in
                guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return false }
                isStarting = isEnabled
                isStopping = false
                return true
            }
            guard maySubmit else { return }
            do {
                if isEnabled {
                    try await capturedProfile.start()
                } else {
                    try await capturedProfile.stop()
                }
            } catch {
                await MainActor.run {
                    guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return }
                    isStarting = false
                    isStopping = false
                    let action = isEnabled ? "start service" : "stop service"
                    alert = AlertState(action: action, error: error)
                }
                return
            }
            await MainActor.run {
                guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return }
                isStopping = false
                if !isEnabled {
                    // A returned stop request is not a confirmed connection state, but it is no
                    // longer a start this control is waiting to confirm.
                    isStarting = false
                }
                // A returned start request is only "request accepted". Keep isStarting for the
                // status observer to clear on .connected (and connect the command client) or on
                // .disconnected. If confirmation arrived before this return, isStarting is already
                // false and is deliberately not set again here.
            }
        }

        /// Submit the stop request for a transition that has stopped moving.
        ///
        /// Deliberately `stop()` and never the toggle - see the emergency exit's comment above.
        /// `ExtensionProfile.stop()` is safe to call more than once and is bounded, so a second press
        /// is neither a second teardown nor a wait that can strand this button. The flag only stops
        /// this control from re-entering while the request is being submitted, and any status change
        /// clears it as well.
        private nonisolated func requestStop(profile capturedProfile: ExtensionProfile, generation: UInt64) async {
            let capturedProfileID = ObjectIdentifier(capturedProfile)
            let maySubmit = await MainActor.run { () -> Bool in
                guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return false }
                isStopping = true
                // The exit takes over from an unconfirmed start. If the system stays disconnected
                // there may be no later status callback to retire that old start wait.
                isStarting = false
                return true
            }
            guard maySubmit else { return }
            do {
                try await capturedProfile.stop()
            } catch {
                await MainActor.run {
                    guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return }
                    isStopping = false
                    alert = AlertState(action: "stop service", error: error)
                }
                return
            }
            await MainActor.run {
                guard generation == operationGeneration, ObjectIdentifier(profile) == capturedProfileID else { return }
                isStopping = false
            }
        }
    }
}

#if os(iOS)
    private struct PrimaryTintModifier: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26.0, *), !Variant.debugNoIOS26 {
                content.tint(.primary)
            } else {
                content
            }
        }
    }
#endif
