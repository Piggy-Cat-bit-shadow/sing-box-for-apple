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
            isStarting || profile.status == .connecting || profile.status == .disconnecting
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
                // Read on the main actor before the task, so the action the reader sees is the
                // action that runs even if the status moves between the press and the task's body.
                let isStalled = isTransitionStalled
                Task {
                    if isStalled {
                        await requestStop()
                    } else {
                        await switchProfile(!profile.status.isConnected)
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
                    Task { @MainActor in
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

        private nonisolated func switchProfile(_ isEnabled: Bool) async {
            do {
                if isEnabled {
                    await MainActor.run { isStarting = true }
                    try await profile.start()
                } else {
                    try await profile.stop()
                }
            } catch {
                await MainActor.run {
                    isStarting = false
                    let action = isEnabled ? "start service" : "stop service"
                    alert = AlertState(action: action, error: error)
                }
            }
        }

        /// Submit the stop request for a transition that has stopped moving.
        ///
        /// Deliberately `stop()` and never the toggle - see the emergency exit's comment above.
        /// `ExtensionProfile.stop()` is safe to call more than once and is bounded, so a second press
        /// is neither a second teardown nor a wait that can strand this button. The flag only stops
        /// this control from re-entering while the request is being submitted, and any status change
        /// clears it as well.
        private nonisolated func requestStop() async {
            await MainActor.run {
                isStopping = true
            }
            do {
                try await profile.stop()
            } catch {
                await MainActor.run {
                    alert = AlertState(action: "stop service", error: error)
                }
            }
            await MainActor.run {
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
